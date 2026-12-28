// SPDX-License-Identifier: Apache-2.0
// Scene lifecycle adapted from FrontBoardAppLauncher; redesigned cancellation,
// identity, cleanup and failure handling. Explicit entry resets the selected
// process before hosting; ordinary teardown does not terminate other apps.
#import "MWSceneSession.h"
#import "MWAssistantPresenterBackdrop.h"
#import "../Core/MWAssistantVideoArea.h"
#import "MWPrivate.h"
#include <signal.h>
#include <errno.h>
#import "../Diagnostics/MWDiagnostics.h"
#import "MWKeyboardFocus.h"
#import "MWSceneInputEnvironment.h"
#import "MWRuntimeDiagnostics.h"
#import "MWApplicationProfile.h"
#import "MWBackgroundLease.h"
#import "MWSceneLayerDiagnostics.h"
#import "MWGuestTermination.h"
#import "MWWorkspaceHost.h"
#import "../Core/MWGuestPolicy.h"
#import "../Core/MWSceneGeometry.h"
#import "../Core/MWGuestLaunchGate.h"
#import "../Core/MWOrientationState.h"
#import "../Core/MWRuntimeTypes.h"
#import "../Core/MWNativeHandoff.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>

static BOOL MWGuestMethod(id object,SEL selector,char result,const char *args) {
    if(!object || ![object respondsToSelector:selector]) return NO;
    Method method=class_getInstanceMethod(object_getClass(object),selector);
    if(!method || method_getNumberOfArguments(method)!=strlen(args)+2) return NO;
    char type[64]={0};method_getReturnType(method,type,sizeof(type));
    if(!MWObjCTypeMatches(type,result)) return NO;
    for(unsigned i=0;i<strlen(args);i++) {
        method_getArgumentType(method,i+2,type,sizeof(type));
        if(!MWObjCTypeMatches(type,args[i])) return NO;
    }
    return YES;
}
static id MWSceneForeground(UIApplicationSceneSettings *settings) {
    SEL getter=@selector(isForeground); // Declared accessor, not the property name.
    @try {
        if(!MWGuestMethod(settings,getter,'B',"") && !MWGuestMethod(settings,getter,'c',"")) return @"unavailable";
        return @([settings isForeground]);
    } @catch(NSException *exception) { (void)exception; return @"exception"; }
}
typedef struct {
    int orientation;
    unsigned mask;
} MWGuestOrientationObservation;
static MWGuestOrientationObservation MWSceneOrientationObservation(id scene) {
    // Capture scalars on the callback queue. Re-reading scene.clientSettings
    // after dispatch could collapse a matching direction and a later exit into
    // two copies of the exit, leaving the retained mask unconfirmed forever.
    id client=MWRuntimeObjectValue(scene,@"clientSettings");
    id orientation=MWRuntimeIntegerValue(client,@"interfaceOrientation");
    id supported=MWRuntimeIntegerValue(client,@"supportedInterfaceOrientations");
    return (MWGuestOrientationObservation){
        .orientation=[orientation isKindOfClass:NSNumber.class] && [orientation integerValue]>=1 && [orientation integerValue]<=4 ?
            [orientation intValue] : 0,
        .mask=[supported isKindOfClass:NSNumber.class] ? [supported unsignedIntValue] : 0
    };
}

@interface MWSceneSession () <MWWorkspaceSceneRequestHandling>
@property(nonatomic,copy,readwrite) NSString *sceneIdentifier;
@end

@implementation MWSceneSession {
    FBApplicationProcessLaunchTransaction *_transaction;
    FBScene *_scene;
    _UIScenePresenter *_presenter;
    RBSProcessHandle *_process;
    MWSceneInputEnvironment *_inputEnvironment;
    dispatch_source_t _monitor;
    void (^_completion)(NSError *);
    BOOL _started, _closed, _visible;
    BOOL _observingInput, _inputKnown, _inputActive;
    NSUInteger _generation;
    CGSize _size;
    UIInterfaceOrientation _orientation;
    NSDictionary *_applicationProfile;
    unsigned _declaredOrientationMask;
    MWGuestOrientationState _guestOrientationState;
    int _clientOrientation;
    MWNativeHandoff _nativeHandoff;
    void (^_nativeCompletion)(NSError *);
    BOOL _cleanupFailed;
    UIEdgeInsets _safeInsets;
    BOOL _diagnosticCapabilitiesRecorded;
    BOOL _clientConnectionObserved;
    NSUInteger _renderEventCount;
    NSDictionary *_lastRenderSnapshot;
    MWBackgroundLease *_backgroundLease;
    BOOL _keepAliveRequested;
    NSDictionary *_lastInputLayers;
    NSUInteger _inputLayerSamples;
    CFTimeInterval _lastInputLayerTime;
    void (^_userCloseAfterLaunch)(NSError *);
    RBSProcessHandle *_ownedProcessForUserClose;
    MWGuestLaunchGate _launchGate;
    BOOL _resetInProgress;
    BOOL _prelaunchSceneAttempted;
    BOOL _launchActivationPending;
    NSUInteger _clientSettingsDiffLogCount;
    RBSProcessIdentity *_launchIdentity;
    __weak id _workspace;
}

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier {
    if((self=[super init])) {
        _bundleIdentifier=[bundleIdentifier copy];
        // Match SpringBoard's default single-window scene identity. SwiftUI and
        // other single-scene apps only attach their UI to this scene; an
        // arbitrary guest identifier leaves the hosted presentation white.
        _sceneIdentifier=_bundleIdentifier.length ? [NSString stringWithFormat:@"sceneID:%@-default",_bundleIdentifier] :
            [@"sceneID:io.github.airskotex.harugalaxy.guest-" stringByAppendingString:NSUUID.UUID.UUIDString];
        _visible=YES; _orientation=UIInterfaceOrientationPortrait;
        _applicationProfile=MWApplicationProfile(bundleIdentifier);
        NSDictionary *values=@{@"UIInterfaceOrientationPortrait":@1,@"UIInterfaceOrientationPortraitUpsideDown":@2,
            @"UIInterfaceOrientationLandscapeRight":@3,@"UIInterfaceOrientationLandscapeLeft":@4};
        for(NSString *name in _applicationProfile[@"declaredOrientations"]) {
            int direction=[values[name] intValue];
            if(MWOrientationIsValid(direction)) _declaredOrientationMask|=1u<<direction;
        }
    }
    return self;
}

- (UIView *)contentView { return _presenter.presentationView; }
- (UIInterfaceOrientation)orientationForWorkspace:(UIInterfaceOrientation)orientation {
    return (UIInterfaceOrientation)MWGuestOrientation((int)orientation,_declaredOrientationMask,_guestOrientationState.retainedMask,
        _clientOrientation,(int)_orientation);
}
- (void)applyGuestOrientationObservation:(MWGuestOrientationObservation)observation {
    NSAssert(NSThread.isMainThread,@"Guest orientation state is main-thread owned");
    _clientOrientation=observation.orientation;
    MWGuestRetainOrientationMask(&_guestOrientationState,observation.mask,_clientOrientation);
}

- (void)startWithSize:(CGSize)size completion:(void (^)(NSError *))completion {
    NSAssert(NSThread.isMainThread,@"Scene sessions are main-thread owned");
    if(_started || _closed) { completion(MWError(10,@"该窗口会话已结束，请重新打开。")); return; }
    if(MWGuestResetPending(self.bundleIdentifier)) { completion(MWError(73,@"该应用的旧进程尚未结束，请稍后重新打开。")); return; }
    _started=YES; _size=size; _completion=[completion copy];
    MWLog(@"guest.application_profile",_applicationProfile);
    [[MWWorkspaceHost sharedHost] registerSession:self bundleIdentifier:self.bundleIdentifier];
    MWLog(@"guest.launch_requested",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,@"width":@(size.width),@"height":@(size.height)});
    NSString *issue=MWSceneCapabilityIssue();
    if(issue) { [self fail:MWError(11,issue)]; return; }
    [self beginProcessLaunch];
}
- (void)beginProcessLaunch {
    if(_closed || !_completion) return;
    NSUInteger generation=++_generation;
    MWLog(@"guest.process_launch_phase",@{@"bundle":self.bundleIdentifier,@"phase":@(_launchGate.phase),@"generation":@(generation)});
    __weak typeof(self) weakSelf=self;
    @try {
        RBSProcessIdentity *identity=[PrivClass(RBSProcessIdentity) identityForEmbeddedApplicationIdentifier:self.bundleIdentifier];
        _launchIdentity=identity;
        [[MWWorkspaceHost sharedHost] install];
        // The provider must RETURN the execution context. Calling
        // -[FBProcessManager launchProcessWithContext:] here looks equivalent,
        // but that method returns void: the provider returned nil, so the
        // transaction built a default context with launchIntent=0. iOS 16+
        // later repairs launchIntent from the scene activation settings;
        // iOS 15 has no copyOrUpdateForSceneActivationWithSettings:, so the
        // guest was started without the foreground launch intent and legacy
        // / single-scene apps never attached their window to our scene.
        _transaction=[[PrivClass(FBApplicationProcessLaunchTransaction) alloc] initWithProcessIdentity:identity executionContextProvider:^id {
            FBMutableProcessExecutionContext *context=[PrivClass(FBMutableProcessExecutionContext) new];
            context.identity=identity; context.environment=@{}; context.launchIntent=4;
            return context;
        }];
        if(!_transaction) { [self fail:MWError(12,@"无法创建应用启动请求。")]; return; }
        [_transaction setCompletionBlock:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                MWSceneSession *strongSelf=weakSelf;
                if(!strongSelf || strongSelf->_closed || strongSelf->_generation!=generation || !strongSelf->_completion) return;
                [strongSelf attachProcess:identity];
            });
        }];
        SEL addObserver=NSSelectorFromString(@"addObserver:");
        if([_transaction respondsToSelector:addObserver]) {
            ((void(*)(id,SEL,id))objc_msgSend)(_transaction,addObserver,self);
            MWLog(@"guest.launch_observer_added",@{@"bundle":self.bundleIdentifier,@"generation":@(generation)});
        } else {
            MWLog(@"guest.launch_observer_unavailable",@{@"bundle":self.bundleIdentifier,@"generation":@(generation)});
        }
        [_transaction begin];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,12*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            MWSceneSession *strongSelf=weakSelf;
            if(strongSelf && !strongSelf->_closed && strongSelf->_generation==generation && strongSelf->_completion)
                [strongSelf fail:MWError(13,@"应用启动超时。请先正常打开该应用一次，再重试小窗。")];
        });
    } @catch(NSException *exception) {
        [self fail:MWError(14,[NSString stringWithFormat:@"应用启动失败：%@",exception.reason])];
    }
}

// Legacy apps (no UIApplicationSceneManifest) create their UIWindow before
// -finishedLaunching completes. SpringBoard publishes their window scene while
// the process is still launching; a scene created only after the launch
// transaction completes arrives too late and the guest keeps an unhosted
// screen-based window (white content, zero scene layers).
- (void)transaction:(id)transaction willLaunchProcess:(id)process {
    if(transaction!=_transaction || !process) return;
    NSUInteger generation=_generation;
    MWLog(@"guest.process_will_launch",@{@"bundle":self.bundleIdentifier,@"generation":@(generation),
        @"pid":MWRuntimeIntegerValue(process,@"pid")});
    dispatch_async(dispatch_get_main_queue(),^{
        MWSceneSession *session=self;
        if(!session || session->_closed || session->_generation!=generation || !session->_completion) return;
        [session prepareSceneDuringLaunch:process];
    });
}
- (void)prepareSceneDuringLaunch:(id)process {
    if(_closed || _scene || _prelaunchSceneAttempted) return;
    _prelaunchSceneAttempted=YES;
    BOOL hasManifest=[_applicationProfile[@"sceneManifest"] isEqual:@"present"];
    NSInteger configurations=[_applicationProfile[@"sceneConfigurationsPresent"] integerValue];
    if(hasManifest && configurations>0) {
        MWLog(@"guest.prelaunch_scene_skipped",@{@"bundle":self.bundleIdentifier,@"reason":@"scene_manifest"});
        return;
    }
    [[MWWorkspaceHost sharedHost] attachToProcess:process reason:@"willLaunchProcess"];
    NSError *error=nil;
    FBScene *scene=[self createGuestSceneWithIdentifier:self.sceneIdentifier specification:nil initialClientSettings:nil error:&error];
    if(!scene) {
        MWLog(@"guest.prelaunch_scene_failed",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,
            @"error":MWErrorFields(error),@"workspace":MWWorkspaceSnapshot(MWRuntimeObjectValue(process,@"workspace"))});
        return;
    }
    if(![self adoptScene:scene]) {
        MWLog(@"guest.prelaunch_scene_adopt_failed",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier});
        @try { [[PrivClass(FBSceneManager) sharedInstance] destroyScene:self.sceneIdentifier withTransitionContext:nil]; }
        @catch(NSException *exception) { (void)exception; }
        _scene=nil;
        return;
    }
    MWLog(@"guest.prelaunch_scene_created",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,
        @"pid":MWRuntimeIntegerValue(process,@"pid"),@"workspace":MWWorkspaceSnapshot(MWRuntimeObjectValue(process,@"workspace")),
        @"sceneManager":MWSceneManagerSnapshot()});
}
// The legacy guest only learns about scenes after its FrontBoard workspace
// handshake. A scene queued before the connection exists is sent by
// FBWorkspace as soon as the connection opens, which can race the guest's
// FBSWorkspaceScenesClient activation and be dropped; the guest then never
// sees the scene and keeps its unhosted window (white screen). Once the
// handshake has definitely completed, replace that prelaunch scene with a
// fresh one so the create message is delivered after the client is live.
- (void)workspaceDidCompleteHandshake:(id)workspace {
    if(_closed || _nativeCompletion || !_scene || !workspace) return;
    id sceneMap=MWRuntimeIvarObject(workspace,"_lock_identifierToSceneMap");
    if([sceneMap isKindOfClass:NSDictionary.class] && !((NSDictionary *)sceneMap)[self.sceneIdentifier]) {
        MWLog(@"guest.handshake_scene_ignored",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,
            @"reason":@"scene_not_in_workspace"});
        return;
    }
    id layers=MWRuntimeObjectValue(MWRuntimeObjectValue(_scene,@"layerManager"),@"layers");
    NSUInteger layerCount=[layers respondsToSelector:@selector(count)] ? ((NSSet *)layers).count : 0;
    if(layerCount>0) {
        MWLog(@"guest.handshake_scene_refresh_skipped",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,
            @"reason":@"layers_present",@"layerCount":@(layerCount)});
        return;
    }
    // Keep the scene published during launch: destroying and recreating it
    // after the guest has already adopted it as its main scene would detach
    // the window the guest is about to bind. The launch activation settings
    // diff (see scheduleLaunchActivation) is what lets legacy guests attach.
    MWLog(@"guest.handshake_scene_preserved",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,
        @"launchActivationPending":@(_launchActivationPending),
        @"reasons":MWRuntimeIntegerValue(MWRuntimeObjectValue(_scene,@"settings"),@"deactivationReasons") ?: @(-1),
        @"workspace":MWWorkspaceSnapshot(workspace)});
    [self observeRendering:@"handshake_preserved"];
}

- (UIMutableApplicationSceneSettings *)newGuestSceneSettings {
    UIMutableApplicationSceneSettings *settings=[PrivClass(UIMutableApplicationSceneSettings) new];
    settings.displayConfiguration=UIScreen.mainScreen.displayConfiguration;
    settings.foreground=_visible;
    settings.frame=[self nativeSceneFrame];
    settings.interfaceOrientation=_orientation;
    [self applyDeviceOrientation:settings];
    settings.level=1;
    settings.canShowAlerts=YES;
    // Keep persistence independent from the shared default scene identity,
    // matching FrontBoardAppLauncher so saved state cannot hijack a guest.
    settings.persistenceIdentifier=NSUUID.UUID.UUIDString;
    settings.peripheryInsets=UIEdgeInsetsZero;
    [self applySafeInsets:settings];
    settings.statusBarDisabled=YES;
    // SpringBoard publishes a launching scene as foreground-inactive with
    // systemAnimation (reason 5) and clears that reason once the launch
    // transition finishes. Legacy apps (no scene manifest) rely on that
    // inactive -> active lifecycle diff to bind their UIWindow to the scene;
    // publishing such a scene already active leaves them with zero layers.
    if(![self applicationAdoptsScenes] && _visible) {
        settings.deactivationReasons=(1ULL<<5);
        _launchActivationPending=YES;
    }
    return settings;
}
- (BOOL)applicationAdoptsScenes {
    return [_applicationProfile[@"sceneManifest"] isEqual:@"present"];
}
- (void)scheduleLaunchActivation {
    if(_closed || _nativeCompletion || !_scene || [self applicationAdoptsScenes] || !_launchActivationPending) return;
    _launchActivationPending=NO;
    NSUInteger generation=_generation;
    __weak typeof(self) weakSelf=self;
    MWLog(@"guest.launch_activation_scheduled",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,
        @"delay":@0.45,@"reasons":MWRuntimeIntegerValue(MWRuntimeObjectValue(_scene,@"settings"),@"deactivationReasons") ?: @(-1)});
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.45*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        MWSceneSession *session=weakSelf;
        if(!session || session->_closed || session->_nativeCompletion || session->_generation!=generation || !session->_scene) return;
        if(!session->_visible) return;
        [session clearLaunchDeactivation:@"after_launch"];
    });
}
- (void)clearLaunchDeactivation:(NSString *)why {
    if(_closed || _nativeCompletion || !_scene) return;
    id settings=MWRuntimeObjectValue(_scene,@"settings");
    NSNumber *before=MWRuntimeIntegerValue(settings,@"deactivationReasons");
    @try {
        [_scene updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            settings.deactivationReasons=0;
        }];
        NSNumber *after=MWRuntimeIntegerValue(MWRuntimeObjectValue(_scene,@"settings"),@"deactivationReasons");
        MWLog(@"guest.launch_activation_sent",@{@"why":why ?: @"unknown",@"bundle":self.bundleIdentifier,
            @"scene":self.sceneIdentifier,@"before":before ?: @(-1),@"after":after ?: @(-1)});
    } @catch(NSException *exception) {
        MWLog(@"guest.launch_activation_failed",@{@"why":why ?: @"unknown",@"reason":exception.reason ?: @"unknown"});
    }
}
- (FBScene *)createGuestSceneWithIdentifier:(NSString *)identifier specification:(id)specification initialClientSettings:(id)initialClientSettings error:(NSError **)error {
    RBSProcessIdentity *identity=_process ? _process.identity : _launchIdentity;
    if(!identity) {
        if(error) *error=MWError(16,@"应用进程尚未就绪，无法创建场景。");
        return nil;
    }
    Class specificationClass=NSClassFromString(@"FBSSceneSpecification");
    Class applicationSpecificationClass=NSClassFromString(@"UIApplicationSceneSpecification");
    BOOL usableSpecification=specificationClass && [specification isKindOfClass:specificationClass] &&
        (!applicationSpecificationClass || [specification isKindOfClass:applicationSpecificationClass]);
    id resolvedSpecification=usableSpecification ? specification : [PrivClass(UIApplicationSceneSpecification) specification];
    FBSMutableSceneDefinition *definition=[PrivClass(FBSMutableSceneDefinition) definition];
    id sceneIdentity=nil;
    Class identityClass=PrivClass(FBSSceneIdentity);
    SEL identityWithWorkspace=NSSelectorFromString(@"identityForIdentifier:workspaceIdentifier:");
    if(identityClass && [identityClass respondsToSelector:identityWithWorkspace])
        sceneIdentity=((id(*)(id,SEL,id,id))objc_msgSend)(identityClass,identityWithWorkspace,identifier,@"FBSceneManager");
    if(!sceneIdentity) sceneIdentity=[identityClass identityForIdentifier:identifier];
    definition.identity=sceneIdentity;
    definition.clientIdentity=[PrivClass(FBSSceneClientIdentity) identityForProcessIdentity:identity];
    definition.specification=resolvedSpecification;
    FBSMutableSceneParameters *parameters=[PrivClass(FBSMutableSceneParameters) parametersForSpecification:resolvedSpecification];
    parameters.settings=[self newGuestSceneSettings];
    Class clientSettingsClass=NSClassFromString(@"FBSSceneClientSettings");
    id client=clientSettingsClass && [initialClientSettings isKindOfClass:clientSettingsClass] ? initialClientSettings : nil;
    if(!client) {
        UIMutableApplicationSceneClientSettings *mutable=[PrivClass(UIMutableApplicationSceneClientSettings) new];
        mutable.interfaceOrientation=_orientation;
        mutable.statusBarStyle=0;
        client=mutable;
    }
    parameters.clientSettings=client;
    id manager=[PrivClass(FBSceneManager) sharedInstance];
    @try {
        id fbProcess=[[PrivClass(FBProcessManager) sharedInstance] processForIdentity:identity];
        id provider=MWRuntimeObjectValue(fbProcess,@"workspace") ?: [fbProcess valueForKey:@"workspace"];
        SEL fullSelector=NSSelectorFromString(@"_createSceneWithDefinition:settings:initialClientSettings:transitionContext:fromRemnant:usingClientProvider:completion:");
        if(provider && manager && [manager respondsToSelector:fullSelector]) {
            id transitionContext=[PrivClass(UIApplicationSceneTransitionContext) new];
            @try { ((void(*)(id,SEL,BOOL))objc_msgSend)(transitionContext,NSSelectorFromString(@"setShouldTakeKeyboardFocus:"),YES); }
            @catch(NSException *exception) { (void)exception; }
            void (^completion)(BOOL)=^(BOOL success) {
                MWLog(@"guest.scene_create_completion",@{@"bundle":self.bundleIdentifier,@"scene":identifier ?: @"none",
                    @"success":@(success),@"provider":NSStringFromClass([provider class])});
            };
            FBScene *scene=((id(*)(id,SEL,id,id,id,id,id,id,id))objc_msgSend)(manager,fullSelector,definition,
                parameters.settings,parameters.clientSettings,transitionContext,nil,provider,[completion copy]);
            if(scene) {
                MWLog(@"guest.scene_created_with_transition",@{@"bundle":self.bundleIdentifier,@"scene":identifier ?: @"none",
                    @"provider":NSStringFromClass([provider class]),@"transition":NSStringFromClass([transitionContext class])});
                return scene;
            }
            MWLog(@"guest.scene_create_full_empty",@{@"bundle":self.bundleIdentifier,@"scene":identifier ?: @"none"});
        }
    } @catch(NSException *exception) {
        MWLog(@"guest.scene_create_full_exception",@{@"bundle":self.bundleIdentifier,@"scene":identifier ?: @"none",
            @"reason":exception.reason ?: @"unknown"});
    }
    FBScene *scene=[manager createSceneWithDefinition:definition initialParameters:parameters];
    if(!scene && error) *error=MWError(16,@"系统未能创建应用场景，可能不支持小窗。");
    return scene;
}
- (BOOL)adoptScene:(FBScene *)scene {
    if(!scene) return NO;
    _scene=scene;
    _clientConnectionObserved=NO;
    if(_process && MWKeyboardFocus.shared.supportsGuestHosting && !_inputEnvironment)
        _inputEnvironment=[[MWSceneInputEnvironment alloc] initWithScene:_scene identifier:self.sceneIdentifier processIdentifier:_process.pid];
    [self observeGuestInput];
    _presenter=[_scene.uiPresentationManager createPresenterWithIdentifier:self.sceneIdentifier];
    if(!_presenter) return NO;
    // The presenter creates an internal background even when its public
    // UIView is clear. Set the hosting context before it publishes layers.
    if (MWIsInterviewAssistant(self.bundleIdentifier.UTF8String)) {
        MWLog(@"display.presenter_background",MWApplyAssistantPresenterBackdrop(_presenter,self.bundleIdentifier));
    }
    [_presenter activate];
    if(!_presenter.presentationView) return NO;
    if(!_visible) [_presenter deactivate];
    if(_process) [MWKeyboardFocus.shared registerGuest:self.sceneIdentifier processIdentifier:_process.pid scene:_scene];
    return YES;
}
- (void)discardBlankSceneForAdoption {
    NSString *oldIdentifier=[self.sceneIdentifier copy];
    if(_observingInput && _scene) {
        @try { ((void(*)(id,SEL,id))objc_msgSend)(_scene,NSSelectorFromString(@"removeObserver:"),self); }
        @catch(NSException *exception) { MWLog(@"keyboard.guest_observer_cleanup_failed",@{@"scene":oldIdentifier}); }
        _observingInput=NO;
    }
    @try { [_presenter deactivate]; [_presenter invalidate]; }
    @catch(NSException *exception) { (void)exception; }
    _presenter=nil;
    [_inputEnvironment invalidate]; _inputEnvironment=nil;
    if(_process) [MWKeyboardFocus.shared unregisterGuest:oldIdentifier];
    if(_scene) {
        @try { [[PrivClass(FBSceneManager) sharedInstance] destroyScene:oldIdentifier withTransitionContext:nil]; }
        @catch(NSException *exception) { MWLog(@"guest.workspace_scene_destroy_failed",@{@"scene":oldIdentifier,@"reason":exception.reason ?: @"unknown"}); }
    }
    _scene=nil;
    _clientConnectionObserved=NO;
}
- (void)handleWorkspaceSceneRequest:(id)options completion:(void (^)(id,NSError *))completion {
    if(!completion) return;
    if(_closed) { completion(nil,MWError(80,@"窗口已关闭。")); return; }
    NSString *requested=MWRuntimeObjectValue(options,@"identifier");
    if(![requested isKindOfClass:NSString.class] || !requested.length) requested=self.sceneIdentifier;
    id specification=MWRuntimeObjectValue(options,@"specification");
    id clientSettings=MWRuntimeObjectValue(options,@"initialClientSettings");
    MWLog(@"guest.workspace_scene_request",@{@"bundle":self.bundleIdentifier,@"requested":requested,
        @"current":self.sceneIdentifier,@"hasScene":@(_scene!=nil),@"clientConnected":@(_clientConnectionObserved),
        @"specification":specification ? NSStringFromClass([specification class]) : @"nil",
        @"clientSettings":clientSettings ? NSStringFromClass([clientSettings class]) : @"nil",
        @"launchIdentity":_launchIdentity ? @"present" : @"nil",@"process":_process ? @(_process.pid) : @"nil"});
    if(_scene && [requested isEqualToString:self.sceneIdentifier]) {
        MWLog(@"guest.workspace_scene_request_reused",@{@"bundle":self.bundleIdentifier,@"scene":requested});
        completion(_scene,nil); return;
    }
    if(_scene && _clientConnectionObserved) {
        MWLog(@"guest.workspace_scene_request_ignored",@{@"bundle":self.bundleIdentifier,@"current":self.sceneIdentifier,@"requested":requested});
        completion(nil,MWError(82,@"已有活动场景，无法替换。")); return;
    }
    BOOL replacing=(_scene!=nil);
    if(replacing) [self discardBlankSceneForAdoption];
    self.sceneIdentifier=requested;
    NSError *error=nil;
    FBScene *scene=[self createGuestSceneWithIdentifier:requested specification:specification initialClientSettings:clientSettings error:&error];
    if(!scene) {
        MWLog(@"guest.workspace_scene_create_failed",@{@"bundle":self.bundleIdentifier,@"scene":requested,@"error":MWErrorFields(error)});
        completion(nil,error ?: MWError(83,@"无法创建应用请求的场景。")); return;
    }
    if(![self adoptScene:scene]) {
        MWLog(@"guest.workspace_scene_adopt_failed",@{@"bundle":self.bundleIdentifier,@"scene":requested});
        completion(nil,MWError(84,@"无法显示应用请求的场景。")); return;
    }
    MWLog(@"guest.workspace_scene_adopted",@{@"bundle":self.bundleIdentifier,@"scene":requested,@"replacing":@(replacing),
        @"hasProcess":@(_process!=nil),@"contentWidth":@(_presenter.presentationView.bounds.size.width),
        @"contentHeight":@(_presenter.presentationView.bounds.size.height),@"sceneManager":MWSceneManagerSnapshot()});
    if(replacing && self.contentViewChangedHandler) self.contentViewChangedHandler(_presenter.presentationView);
    completion(_scene,nil);
}

- (void)attachProcess:(RBSProcessIdentity *)identity {
    @try {
        NSError *error=nil;
        RBSProcessPredicate *predicate=[PrivClass(RBSProcessPredicate) predicateMatchingIdentity:identity];
        _process=[PrivClass(RBSProcessHandle) handleForPredicate:predicate error:&error];
        MWLog(@"guest.process",@{@"bundle":self.bundleIdentifier,@"pid":@(_process.pid),@"error":MWErrorFields(error)});
        if(!_process || _process.pid<=0) { [self fail:error ?: MWError(15,@"未能取得应用进程。")]; return; }
        _ownedProcessForUserClose=_process;
        if(_userCloseAfterLaunch) {
            void (^closed)(NSError *)=_userCloseAfterLaunch; _userCloseAfterLaunch=nil;
            [self closeAfterUserRequest:closed]; return;
        }
        MWGuestLaunchAction action=MWGuestLaunchResolved(&_launchGate,_process.pid);
        if(action==MWGuestLaunchReset) { [self resetBeforeHosting]; return; }
        if(action==MWGuestLaunchFail) { [self fail:MWError(74,@"系统仍返回旧应用进程，未创建重复小窗。请手动结束原应用后重试。")]; return; }
        if(action!=MWGuestLaunchAttach) return;
        [[PrivClass(FBProcessManager) sharedInstance] registerProcessForAuditToken:_process.auditToken];
        id fbProcess=[[PrivClass(FBProcessManager) sharedInstance] processForIdentity:_process.identity];
        id workspace=MWRuntimeObjectValue(fbProcess,@"workspace");
        _workspace=workspace;
        [[MWWorkspaceHost sharedHost] attachToProcess:fbProcess reason:@"attach"];
        MWLog(@"guest.workspace_attach",@{@"bundle":self.bundleIdentifier,@"pid":@(_process.pid),
            @"fbProcess":fbProcess ? NSStringFromClass([fbProcess class]) : @"nil",
            @"workspace":MWWorkspaceSnapshot(workspace),@"sceneManager":MWSceneManagerSnapshot(),
            @"existingScene":self.sceneIdentifier,@"hasScene":@(_scene!=nil)});
        if(!_scene) {
            NSError *sceneError=nil;
            _scene=[self createGuestSceneWithIdentifier:self.sceneIdentifier specification:nil initialClientSettings:nil error:&sceneError];
            if(!_scene) { [self fail:sceneError ?: MWError(16,@"此应用未提供可显示的场景，可能不支持小窗。")]; return; }
        }
        if(!_presenter) {
            if(![self adoptScene:_scene]) { [self fail:MWError(16,@"此应用未提供可显示的小窗视图。")]; return; }
        }
        if(!_inputEnvironment && _scene && MWKeyboardFocus.shared.supportsGuestHosting)
            _inputEnvironment=[[MWSceneInputEnvironment alloc] initWithScene:_scene identifier:self.sceneIdentifier processIdentifier:_process.pid];
        if(!_presenter.presentationView) { [self fail:MWError(16,@"应用未提供可显示的小窗视图。")]; return; }
        [self updateBackgroundLease];
        [MWKeyboardFocus.shared registerGuest:self.sceneIdentifier processIdentifier:_process.pid scene:_scene];
        MWLog(@"guest.presenter_ready",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,@"pid":@(_process.pid),@"note":@"presenter object only; first frame not observed"});
        [self scheduleLaunchActivation];
        _transaction=nil;
        void (^completion)(NSError *)=_completion; _completion=nil;
        if(completion) completion(nil);
        [self observeRendering:@"presenter_attached"];
        NSUInteger renderGeneration=_generation;
        __weak typeof(self) renderSelf=self;
        for(NSNumber *delay in @[@0.5,@2.0,@6.0,@12.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay.doubleValue*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
                MWSceneSession *session=renderSelf;
                if(session && !session->_closed && !session->_nativeCompletion && session->_generation==renderGeneration)
                    [session observeRendering:[NSString stringWithFormat:@"after_%g",delay.doubleValue]];
            });
        }
        [self readGuestInputState];
        if(!_closed) [self startMonitoring];
    } @catch(NSException *exception) {
        [self fail:MWError(17,[NSString stringWithFormat:@"建立小窗失败：%@",exception.reason])];
    }
}
- (void)resetBeforeHosting {
    _resetInProgress=YES; ++_generation; // Invalidate the first launch deadline.
    if(_scene) [self discardBlankSceneForAdoption];
    _prelaunchSceneAttempted=NO;
    [_transaction setCompletionBlock:nil]; _transaction=nil;
    if(self.startupStatusHandler) self.startupStatusHandler(@"正在结束原应用播放…\n随后重新打开小窗");
    __weak typeof(self) weakSelf=self;
    MWResetGuestForHosting(self.bundleIdentifier,_process,^{
        MWSceneSession *session=weakSelf;
        if(!session || session->_closed) return;
        if(session.startupStatusHandler) session.startupStatusHandler(@"系统仍在结束旧进程\n可从系统多任务界面手动结束原应用");
        if(session.closeProgressHandler) session.closeProgressHandler();
    },^(NSError *error) {
        MWSceneSession *session=weakSelf;
        if(!session) return;
        session->_resetInProgress=NO;
        if(session->_userCloseAfterLaunch) {
            void (^closed)(NSError *)=session->_userCloseAfterLaunch; session->_userCloseAfterLaunch=nil;
            [session close]; closed(error); return;
        }
        MWGuestLaunchAction action=MWGuestLaunchResetFinished(&session->_launchGate,error==nil);
        if(session->_closed || action==MWGuestLaunchIgnore) return;
        if(action==MWGuestLaunchFail) { [session fail:error ?: MWError(74,@"无法结束旧进程，已停止创建小窗。")]; return; }
        session->_process=nil;
        if(session.startupStatusHandler) session.startupStatusHandler(@"原应用已结束，正在打开小窗…");
        [session beginProcessLaunch];
    });
}
- (void)observeGuestInput {
    SEL add=NSSelectorFromString(@"addObserver:"),remove=NSSelectorFromString(@"removeObserver:");
    if(!MWGuestMethod(_scene,add,'v',"@") || !MWGuestMethod(_scene,remove,'v',"@")) {
        MWLog(@"keyboard.guest_observer_unavailable",@{@"scene":self.sceneIdentifier}); return;
    }
    @try {
        _observingInput=YES;
        ((void(*)(id,SEL,id))objc_msgSend)(_scene,add,self);
    } @catch(NSException *exception) {
        MWLog(@"keyboard.guest_observer_failed",@{@"reason":exception.reason ?: @"unknown"});
    }
}
- (void)scene:(id)scene didUpdateClientSettingsWithDiff:(id)diff oldClientSettings:(id)old transitionContext:(id)context {
    (void)diff; (void)old; (void)context;
    if(_clientSettingsDiffLogCount<12 && scene==_scene) {
        _clientSettingsDiffLogCount++;
        id clientSettings=MWRuntimeObjectValue(scene,@"clientSettings");
        MWLog(@"guest.client_settings_diff",@{@"bundle":self.bundleIdentifier,@"ordinal":@(_clientSettingsDiffLogCount),
            @"interfaceOrientation":MWRuntimeIntegerValue(clientSettings,@"interfaceOrientation") ?: @(-1),
            @"statusBarStyle":MWRuntimeIntegerValue(clientSettings,@"statusBarStyle") ?: @(-1),
            @"systemInputActive":MWRuntimeIntegerValue(clientSettings,@"systemInputActive") ?: @(-1),
            @"supportedInterfaceOrientations":MWRuntimeIntegerValue(clientSettings,@"supportedInterfaceOrientations") ?: @(-1)});
    }
    MWGuestOrientationObservation observation=MWSceneOrientationObservation(scene);
    __weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_main_queue(),^{
        MWSceneSession *session=weakSelf;
        if(session && !session->_closed && session->_scene==scene) {
            [session readGuestInputState];
            [session applyGuestOrientationObservation:observation];
            if(session.presentationGeometryHandler) session.presentationGeometryHandler();
        }
    });
}
- (void)scene:(id)scene didCompleteUpdateWithContext:(id)context error:(NSError *)error {
    (void)context;
    __weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_main_queue(),^{
        MWSceneSession *session=weakSelf;
        if(!session || session->_closed || session->_scene!=scene) return;
        if(error) MWLog(@"guest.geometry_update_failed",@{@"scene":session.sceneIdentifier,@"error":MWErrorFields(error)});
        if(session.presentationGeometryHandler) session.presentationGeometryHandler();
    });
}
- (void)scene:(id)scene clientDidConnect:(id)client {
    (void)client;
    MWGuestOrientationObservation observation=MWSceneOrientationObservation(scene);
    __weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_main_queue(),^{
        MWSceneSession *session=weakSelf;
        if(!session || session->_closed || session->_scene!=scene) return;
        session->_clientConnectionObserved=YES; [session observeRendering:@"client_connected"];
        [session applyGuestOrientationObservation:observation];
        if(session.presentationGeometryHandler) session.presentationGeometryHandler();
    });
}
- (void)sceneContentStateDidChange:(id)scene {
    __weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_main_queue(),^{
        MWSceneSession *session=weakSelf;
        if(session && !session->_closed && session->_scene==scene && !session->_nativeCompletion)
            [session observeRendering:@"content_state_changed"];
    });
}
- (NSDictionary *)renderDiagnosticSnapshot {
    id manager=MWRuntimeObjectValue(_scene,@"layerManager");
    id layers=MWRuntimeObjectValue(manager,@"layers");
    NSArray *list=[layers isKindOfClass:NSOrderedSet.class] ? [layers array] :
        ([layers isKindOfClass:NSSet.class] ? [layers allObjects] : ([layers isKindOfClass:NSArray.class] ? layers : nil));
    NSUInteger nonKeyboard=0; BOOL typesKnown=list.count<=64;
    for(id layer in list) {
        if(!typesKnown) break;
        id keyboard=MWRuntimeBoolValue(layer,@"isKeyboardLayer");
        id proxy=MWRuntimeBoolValue(layer,@"isKeyboardProxyLayer");
        if(![keyboard isKindOfClass:NSNumber.class] || ![proxy isKindOfClass:NSNumber.class]) { typesKnown=NO; break; }
        if(![keyboard boolValue] && ![proxy boolValue]) nonKeyboard++;
    }
    return @{@"sceneValid":MWRuntimeBoolValue(_scene,@"isValid"),@"legacyScene":MWRuntimeBoolValue(_scene,@"_isLegacy"),
        @"legacyIvar":MWRuntimeIvarBoolean(_scene,"_legacy"),@"activeIvar":MWRuntimeIvarBoolean(_scene,"_active"),
        @"contentState":MWRuntimeIntegerValue(_scene,@"contentState"),@"clientConnectionObserved":@(_clientConnectionObserved),
        @"layerCount":list ? @(list.count) : @"unavailable",
        @"nonKeyboardLayerCount":list && typesKnown ? @(nonKeyboard) : @"unavailable",
        @"presenterActive":MWRuntimeBoolValue(_presenter,@"isActive"),@"presenterHosting":MWRuntimeBoolValue(_presenter,@"isHosting"),
        @"foreground":MWSceneForeground(MWRuntimeObjectValue(_scene,@"settings")),@"visibleRequested":@(_visible),
        @"width":@(_size.width),@"height":@(_size.height),
        @"clientHandle":MWRuntimeObjectValue(_scene,@"clientHandle") ? NSStringFromClass([MWRuntimeObjectValue(_scene,@"clientHandle") class]) : @"nil",
        @"clientBundle":MWRuntimeObjectValue(MWRuntimeObjectValue(_scene,@"clientHandle"),@"bundleIdentifier") ?: @"unavailable",
        @"clientLegacyProcess":MWRuntimeObjectValue(MWRuntimeObjectValue(_scene,@"clientHandle"),@"legacyProcess") ? NSStringFromClass([MWRuntimeObjectValue(MWRuntimeObjectValue(_scene,@"clientHandle"),@"legacyProcess") class]) : @"nil",
        @"clientProcessHandle":MWRuntimeObjectValue(MWRuntimeObjectValue(_scene,@"clientHandle"),@"processHandle") ? NSStringFromClass([MWRuntimeObjectValue(MWRuntimeObjectValue(_scene,@"clientHandle"),@"processHandle") class]) : @"nil",
        @"sceneWorkspaceIdentifier":MWRuntimeObjectValue(_scene,@"workspaceIdentifier") ?: @"nil",
        @"deactivationReasons":MWRuntimeIntegerValue(MWRuntimeObjectValue(_scene,@"settings"),@"deactivationReasons") ?: @(-1),
        @"hostScene":MWWorkspaceSceneSnapshot(MWRuntimeIvarObject(_scene,"_client")),
        @"workspace":MWWorkspaceSnapshot(_workspace),@"sceneManager":MWSceneManagerSnapshot()};
}
- (void)observeRendering:(NSString *)reason {
    [self observeInputLayers:reason];
    if(_closed || !_scene || _renderEventCount>=24) return;
    NSDictionary *snapshot=[self renderDiagnosticSnapshot];
    if([reason isEqual:@"content_state_changed"] && [snapshot isEqual:_lastRenderSnapshot]) return;
    _lastRenderSnapshot=snapshot; _renderEventCount++;
    MWLog(@"guest.render_probe",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,@"reason":reason,
        @"ordinal":@(_renderEventCount),@"render":snapshot,@"meaning":@"layer_registration_only_not_pixels"});
}
- (void)observeInputLayers:(NSString *)reason {
    if(_closed || !_scene || !_visible || _nativeCompletion || _inputLayerSamples>=60) return;
    CFTimeInterval now=CACurrentMediaTime();
    if(_lastInputLayerTime>0 && now-_lastInputLayerTime<0.3) return;
    _lastInputLayerTime=now;
    NSDictionary *layers=MWSceneLayerSnapshot(_scene,_presenter);
    if([layers isEqual:_lastInputLayers]) return;
    _lastInputLayers=layers; _inputLayerSamples++;
    MWLog(@"keyboard.guest_layers",@{@"scene":self.sceneIdentifier,@"bundle":self.bundleIdentifier,@"reason":reason,
        @"ordinal":@(_inputLayerSamples),@"layers":layers,@"focus":[MWKeyboardFocus.shared diagnosticSnapshotWithCapabilities:NO]});
    // Capture bottom probes while the guest is still present, rather than
    // only after settings/export have changed focus or collected the windows.
    [NSNotificationCenter.defaultCenter postNotificationName:MWKeyboardDiagnosticSampleNotification object:self
        userInfo:@{@"reason":@"guest_layer_change",@"capabilities":@NO}];
}
- (void)readGuestInputState {
    if(_closed || !_scene) return;
    @try {
        SEL settings=NSSelectorFromString(@"clientSettings"),active=NSSelectorFromString(@"systemInputActive");
        if(!MWGuestMethod(_scene,settings,'@',"")) return;
        id client=((id(*)(id,SEL))objc_msgSend)(_scene,settings);
        if(!MWGuestMethod(client,active,'B',"") && !MWGuestMethod(client,active,'c',"")) {
            if(!_inputKnown) MWLog(@"keyboard.guest_state_unavailable",@{@"scene":self.sceneIdentifier});
            _inputKnown=YES; return;
        }
        BOOL wantsInput=((BOOL(*)(id,SEL))objc_msgSend)(client,active);
        if(_inputKnown && _inputActive==wantsInput) return;
        _inputKnown=YES; _inputActive=wantsInput;
        MWLog(@"keyboard.guest_input_state",@{@"scene":self.sceneIdentifier,@"pid":@(_process.pid),@"systemInputActive":@(wantsInput)});
        if(wantsInput && _visible && self.inputRequestHandler) self.inputRequestHandler();
    } @catch(NSException *exception) {
        MWLog(@"keyboard.guest_state_unavailable",@{@"scene":self.sceneIdentifier,@"reason":exception.reason ?: @"unknown"});
    }
}
- (NSDictionary *)inputDiagnosticSnapshotWithCapabilities:(BOOL)capabilities {
    id client=MWRuntimeObjectValue(_scene,@"clientSettings");
    id settings=MWRuntimeObjectValue(_scene,@"settings");
    NSString *safeSelector=@"safeAreaInsetsPortrait";
    if(_orientation==UIInterfaceOrientationLandscapeLeft) safeSelector=@"safeAreaInsetsLandscapeLeft";
    else if(_orientation==UIInterfaceOrientationLandscapeRight) safeSelector=@"safeAreaInsetsLandscapeRight";
    else if(_orientation==UIInterfaceOrientationPortraitUpsideDown) safeSelector=@"safeAreaInsetsPortraitUpsideDown";
    NSMutableDictionary *snapshot=[@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,
        @"pid":@(_process.pid),@"closed":@(_closed),@"visibleRequested":@(_visible),@"observingInput":@(_observingInput),
        @"keepAliveRequested":@(_keepAliveRequested),@"keepAliveGranted":@(self.keepAliveGranted),
        @"inputKnown":@(_inputKnown),@"lastInputActive":@(_inputActive),
        @"systemInputActive":MWRuntimeBoolValue(client,@"systemInputActive"),
        @"foreground":MWSceneForeground(settings),@"sceneActive":MWRuntimeBoolValue(_scene,@"isActive"),
        @"presenterActive":MWRuntimeBoolValue(_presenter,@"isActive"),@"presenterHosting":MWRuntimeBoolValue(_presenter,@"isHosting"),
        @"safeAreaRequested":@[@(_safeInsets.top),@(_safeInsets.left),@(_safeInsets.bottom),@(_safeInsets.right)],
        @"safeAreaReported":MWRuntimeInsetsValue(settings,safeSelector),@"orientation":@(_orientation),
        @"nativeFrameReported":MWRuntimeRectValue(settings,@"frame"),
        @"orientationReported":MWRuntimeIntegerValue(settings,@"interfaceOrientation"),
        @"clientOrientation":MWRuntimeIntegerValue(client,@"interfaceOrientation"),
        @"clientSupportedOrientations":MWRuntimeIntegerValue(client,@"supportedInterfaceOrientations"),
        @"declaredOrientationMask":@(_declaredOrientationMask),
        @"retainedClientOrientationMask":@(_guestOrientationState.retainedMask),
        @"retainedClientOrientationMaskConfirmed":@(_guestOrientationState.maskConfirmed),
        @"render":[self renderDiagnosticSnapshot],
        @"inputLayers":MWSceneLayerSnapshot(_scene,_presenter),
        @"assistantPresenterBackdrop":MWIsInterviewAssistant(self.bundleIdentifier.UTF8String) ? MWAssistantPresenterBackdropSnapshot(_presenter) : @{@"status":@"not-assistant"},
        @"inputEnvironment":_inputEnvironment ? [_inputEnvironment diagnosticSnapshot] : @{@"registered":@NO}} mutableCopy];
    if(capabilities || (!_diagnosticCapabilitiesRecorded && _scene)) {
        _diagnosticCapabilitiesRecorded=(_scene!=nil);
        id uiClient=MWRuntimeObjectValue(_scene,@"uiClientSettings");
        snapshot[@"uiSystemInputActive"]=MWRuntimeBoolValue(uiClient,@"systemInputActive");
        snapshot[@"methods"]=@{
        @"inputActive":MWRuntimeMethodSnapshot(client,@"systemInputActive"),@"sceneToken":MWRuntimeMethodSnapshot(_scene,@"identityToken"),
        @"uiInputActive":MWRuntimeMethodSnapshot(uiClient,@"systemInputActive"),
        @"deactivate":MWRuntimeMethodSnapshot(_scene,@"deactivate:"),
        @"settingsUpdate":MWRuntimeMethodSnapshot(_scene,@"updateSettings:withTransitionContext:completion:")};
    }
    return snapshot;
}

- (void)startMonitoring {
    __weak typeof(self) weakSelf=self;
    _monitor=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    dispatch_source_set_timer(_monitor,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),2*NSEC_PER_SEC,NSEC_PER_SEC/2);
    dispatch_source_set_event_handler(_monitor,^{
        MWSceneSession *strongSelf=weakSelf;
        if(!strongSelf || strongSelf->_closed) return;
        pid_t pid=strongSelf->_process.pid;
        if(pid<=0 || (kill(pid,0)==-1 && errno==ESRCH))
            [strongSelf fail:MWError(18,@"应用已退出，可重新打开小窗。")];
        else if(strongSelf->_visible) { [strongSelf readGuestInputState]; [strongSelf observeInputLayers:@"periodic_change_check"]; }
    });
    dispatch_resume(_monitor);
}

- (void)applySafeInsets:(UIMutableApplicationSceneSettings *)settings {
    // Each field is expressed in that orientation's scene coordinates.
    // Reset unused orientations so an old offscreen edge cannot survive rotation.
    settings.safeAreaInsetsPortrait=UIEdgeInsetsZero;
    settings.safeAreaInsetsPortraitUpsideDown=UIEdgeInsetsZero;
    settings.safeAreaInsetsLandscapeLeft=UIEdgeInsetsZero;
    settings.safeAreaInsetsLandscapeRight=UIEdgeInsetsZero;
    switch(_orientation) {
        case UIInterfaceOrientationLandscapeLeft: settings.safeAreaInsetsLandscapeLeft=_safeInsets; break;
        case UIInterfaceOrientationLandscapeRight: settings.safeAreaInsetsLandscapeRight=_safeInsets; break;
        case UIInterfaceOrientationPortraitUpsideDown: settings.safeAreaInsetsPortraitUpsideDown=_safeInsets; break;
        default: settings.safeAreaInsetsPortrait=_safeInsets; break;
    }
}
- (void)updateSize:(CGSize)size orientation:(UIInterfaceOrientation)orientation safeAreaInsets:(UIEdgeInsets)insets {
    if(_closed || _nativeCompletion || !isfinite(size.width) || !isfinite(size.height) || size.width<1 || size.height<1) return;
    UIInterfaceOrientation previous=_orientation;
    _size=size;
    _safeInsets=insets;
    if(orientation!=UIInterfaceOrientationUnknown) _orientation=orientation;
    if(!_scene) return;
    MWTrace(@"guest.logical_geometry",@{@"bundle":self.bundleIdentifier,@"width":@(size.width),@"height":@(size.height),@"orientation":@(orientation),
        @"nativeFrame":NSStringFromCGRect([self nativeSceneFrame]),
        @"safeInsets":@[@(insets.top),@(insets.left),@(insets.bottom),@(insets.right)]});
    @try {
        UIInterfaceOrientation resolved=_orientation;
        [_scene updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            settings.frame=[self nativeSceneFrame]; settings.interfaceOrientation=resolved;
            [self applyDeviceOrientation:settings];
            [self applySafeInsets:settings];
        }];
        if(previous!=resolved) {
            id settings=MWRuntimeObjectValue(_scene,@"settings"),client=MWRuntimeObjectValue(_scene,@"clientSettings");
            MWLog(@"guest.orientation_submitted",@{@"requested":@(resolved),
                @"settingsReported":MWRuntimeIntegerValue(settings,@"interfaceOrientation"),
                @"clientReported":MWRuntimeIntegerValue(client,@"interfaceOrientation"),
                @"clientSupportedOrientations":MWRuntimeIntegerValue(client,@"supportedInterfaceOrientations"),
                @"note":@"settings submission only; client rendering and touch require device validation"});
        }
    } @catch(NSException *exception) {
        [self fail:MWError(19,[NSString stringWithFormat:@"更新小窗尺寸失败：%@",exception.reason])];
    }
}
- (CGRect)nativeSceneFrame {
    MWRect native=MWSceneFrameForInterface((MWRect){0,0,_size.width,_size.height},(int)_orientation);
    return CGRectMake(native.x,native.y,native.width,native.height);
}

- (void)setVisible:(BOOL)visible {
    [self setVisible:visible keepAlive:NO];
}
- (BOOL)keepAliveRequested { return _keepAliveRequested; }
- (BOOL)keepAliveGranted { return _keepAliveRequested && _backgroundLease.valid; }
- (void)updateBackgroundLease {
    if(!_keepAliveRequested || _closed || _nativeCompletion || _visible) {
        [_backgroundLease invalidate]; _backgroundLease=nil; return;
    }
    if(!_process || _process.pid<=0 || _backgroundLease) return;
    _backgroundLease=[MWBackgroundLease new]; NSError *error=nil;
    BOOL requested=[_backgroundLease acquireForProcess:_process.pid name:@"HaruGalaxy minimized guest" error:&error];
    MWLog(@"guest.keepalive",@{@"bundle":self.bundleIdentifier,@"pid":@(_process.pid),
        @"requested":@(requested),@"granted":@(_backgroundLease.valid),@"error":MWErrorFields(error)});
}
- (void)setVisible:(BOOL)visible keepAlive:(BOOL)keepAlive {
    if(_closed || _nativeCompletion) return;
    _keepAliveRequested=keepAlive && !visible;
    BOOL visibilityChanged=_visible!=visible;
    _visible=visible;
    [self updateBackgroundLease];
    if(!visibilityChanged) return;
    if(!visible) [self releaseKeyboardFocus];
    MWTrace(@"guest.visibility",@{@"bundle":self.bundleIdentifier,@"visible":@(visible)});
    @try {
        [_scene updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) { settings.foreground=visible; }];
        if(visible) [_presenter activate]; else [_presenter deactivate];
        if(visible && ![self applicationAdoptsScenes] && !_launchActivationPending) [self clearLaunchDeactivation:@"became_visible"];
    } @catch(NSException *exception) {
        [self fail:MWError(20,[NSString stringWithFormat:@"更新窗口状态失败：%@",exception.reason])];
    }
}
- (void)applyDeviceOrientation:(UIMutableApplicationSceneSettings *)settings {
    SEL device=NSSelectorFromString(@"setDeviceOrientation:"),enabled=NSSelectorFromString(@"setDeviceOrientationEventsEnabled:");
    if(MWGuestMethod(settings,device,'v',"q"))
        ((void(*)(id,SEL,NSInteger))objc_msgSend)(settings,device,MWDeviceOrientationForInterface((int)_orientation));
    if(MWGuestMethod(settings,enabled,'v',"B") || MWGuestMethod(settings,enabled,'v',"c"))
        ((void(*)(id,SEL,BOOL))objc_msgSend)(settings,enabled,YES);
}
- (void)requestKeyboardFocusInWindow:(UIWindow *)window {
    if(!_closed && _visible && _scene && _presenter.presentationView.window==window)
        [MWKeyboardFocus.shared focusGuest:self.sceneIdentifier inWindow:window];
}
- (void)refreshKeyboardFocusInWindow:(UIWindow *)window {
    if(!_closed && _visible && _scene && _presenter.presentationView.window==window)
        [MWKeyboardFocus.shared refreshGuest:self.sceneIdentifier inWindow:window];
}
- (void)releaseKeyboardFocus { [MWKeyboardFocus.shared releaseGuest:self.sceneIdentifier]; }

- (void)fail:(NSError *)error {
    if(_closed) return;
    MWLog(@"guest.failed",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,@"error":MWErrorFields(error)});
    void (^completion)(NSError *)=_completion;
    void (^failure)(NSError *)=self.failureHandler;
    void (^userClose)(NSError *)=_userCloseAfterLaunch; _userCloseAfterLaunch=nil;
    [self close];
    if(userClose) { userClose(error); return; }
    if(completion) completion(error); else if(failure) failure(error);
}

- (void)close {
    if(_closed) return;
    void (^nativeCompletion)(NSError *)=_nativeCompletion; _nativeCompletion=nil;
    MWNativeHandoffCancel(&_nativeHandoff);
    MWGuestLaunchCancel(&_launchGate);
    MWLog(@"guest.close",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier});
    _closed=YES; ++_generation; _completion=nil; self.failureHandler=nil; self.inputRequestHandler=nil;
    self.presentationGeometryHandler=nil; self.startupStatusHandler=nil;
    [self tearDown];
    if(nativeCompletion) nativeCompletion(MWError(63,@"原应用切换已取消，未发送打开请求。"));
}
- (void)closeAfterUserRequest:(void (^)(NSError *))completion {
    if(_userCloseAfterLaunch) { completion(MWError(72,@"该应用正在关闭。")); return; }
    if(_resetInProgress) {
        _userCloseAfterLaunch=[completion copy]; MWGuestLaunchCancel(&_launchGate);
        self.failureHandler=nil; self.inputRequestHandler=nil; return;
    }
    if(!_process && _transaction && _completion && !_closed) {
        // Do not cancel launch bookkeeping before learning its exact handle:
        // otherwise a late launch could survive the user's Close action.
        _userCloseAfterLaunch=[completion copy]; self.failureHandler=nil; self.inputRequestHandler=nil;
        _visible=NO; _keepAliveRequested=NO; return;
    }
    id process=_process ?: _ownedProcessForUserClose; // Retain the original handle across local teardown.
    // Device feedback shows local scene release does not establish seamless
    // native relaunch. Do NOT wait for native handoff before termination:
    // that would allow an app opened from Home to reuse the old process.
    [self close];
    MWLog(@"guest.user_close_cleanup",@{@"bundle":self.bundleIdentifier,@"cleanupFailed":@(_cleanupFailed)});
    MWEndOwnedGuest(process,self.closeProgressHandler,completion);
}

- (MWNativeRoute)nativeHandoffRoute {
    id manager=[PrivClass(FBSceneManager) sharedInstance];
    BOOL cleanup=MWGuestMethod(manager,NSSelectorFromString(@"destroyScene:withTransitionContext:"),'v',"@@") &&
        MWGuestMethod(manager,NSSelectorFromString(@"sceneWithIdentifier:"),'@',"@") &&
        (!_presenter || (MWGuestMethod(_presenter,@selector(deactivate),'v',"") &&
            MWGuestMethod(_presenter,@selector(invalidate),'v',"")));
    id settings=MWRuntimeObjectValue(_scene,@"settings");
    id mutableSettings=MWGuestMethod(settings,@selector(mutableCopy),'@',"") ? [settings mutableCopy] : nil;
    SEL foregroundSetter=NSSelectorFromString(@"setForeground:");
    BOOL settingsRoute=MWGuestMethod(_scene,NSSelectorFromString(@"updateSettings:withTransitionContext:completion:"),'v',"@@@") &&
        [MWSceneForeground(settings) isKindOfClass:NSNumber.class] &&
        (MWGuestMethod(mutableSettings,foregroundSetter,'v',"B") || MWGuestMethod(mutableSettings,foregroundSetter,'v',"c"));
    return MWNativeHandoffChoose(MWGuestMethod(_scene,NSSelectorFromString(@"deactivate:"),'v',"@"),settingsRoute,cleanup);
}
- (NSError *)originalApplicationHandoffIssue {
    if(MWGuestResetPending(self.bundleIdentifier) ||
       (_started && !_closed && !MWGuestLaunchAllowsHandoff(&_launchGate,_resetInProgress)))
        return MWError(73,@"该应用正在重建小窗，请等待完成后再切回原应用。");
    if(_nativeCompletion) return MWError(63,@"该窗口正在切换，请稍后再试。");
    if(_cleanupFailed || [MWKeyboardFocus.shared hasPendingCleanup])
        return MWError(66,@"小窗输入清理未完成，已保留当前窗口。请导出诊断并重启初春星河。");
    if(_closed || !_scene) return nil;
    @try {
        MWNativeRoute route=[self nativeHandoffRoute];
        MWLog(@"native_handoff.capabilities",@{@"scene":self.sceneIdentifier,@"route":@(route),
            @"deactivate":MWRuntimeMethodSnapshot(_scene,@"deactivate:"),
            @"settingsUpdate":MWRuntimeMethodSnapshot(_scene,@"updateSettings:withTransitionContext:completion:"),
            @"foregroundGetter":MWRuntimeMethodSnapshot(MWRuntimeObjectValue(_scene,@"settings"),NSStringFromSelector(@selector(isForeground))),
            @"sceneLookup":MWRuntimeMethodSnapshot([PrivClass(FBSceneManager) sharedInstance],@"sceneWithIdentifier:")});
        return route==MWNativeRouteUnavailable ? MWError(64,@"当前系统没有可用的应用切换接口，已保留小窗。请导出诊断；也可先关闭小窗，再从主屏幕打开应用。") : nil;
    } @catch(NSException *exception) {
        MWLog(@"native_handoff.preflight_failed",@{@"scene":self.sceneIdentifier,@"exception":exception.name ?: @"unknown"});
        return MWError(64,@"无法检查应用切换接口，已保留小窗。请导出诊断。");
    }
}
- (void)closeForOriginalApplication:(void (^)(NSError *))completion {
    NSError *issue=[self originalApplicationHandoffIssue];
    if(issue) { completion(issue); return; }
    if(_closed) { completion(nil); return; }
    MWNativeRoute route=MWNativeRouteUnavailable;
    @try { if(_scene) route=[self nativeHandoffRoute]; }
    @catch(NSException *exception) {
        completion(MWError(64,@"场景接口检查失败，未发送打开请求。")); return;
    }
    _nativeCompletion=[completion copy]; _visible=NO; _generation++;
    [_backgroundLease invalidate]; _backgroundLease=nil; _keepAliveRequested=NO;
    _completion=nil; self.failureHandler=nil; self.inputRequestHandler=nil;
    [self releaseKeyboardFocus];
    uint64_t generation=MWNativeHandoffBegin(&_nativeHandoff,NSProcessInfo.processInfo.systemUptime);
    if(!_scene) {
        MWNativeHandoffDeactivated(&_nativeHandoff,generation);
        [self pollNativeHandoff:generation]; return;
    }
    MWLog(@"native_handoff.deactivating",@{@"bundle":self.bundleIdentifier,@"scene":self.sceneIdentifier,@"route":@(route)});
    __weak typeof(self) weakSelf=self;
    @try {
        id active=MWRuntimeBoolValue(_scene,@"isActive");
        id foreground=MWSceneForeground(MWRuntimeObjectValue(_scene,@"settings"));
        if([foreground isKindOfClass:NSNumber.class] && ![foreground boolValue] &&
           ([active isKindOfClass:NSNumber.class] && ![active boolValue])) {
            MWNativeHandoffDeactivated(&_nativeHandoff,generation);
            [self pollNativeHandoff:generation]; return;
        }
        dispatch_block_t acknowledged=^{
            dispatch_async(dispatch_get_main_queue(),^{
                MWSceneSession *session=weakSelf;
                if(!session || !session->_nativeCompletion || generation!=session->_nativeHandoff.generation) return;
                id current=MWSceneForeground(MWRuntimeObjectValue(session->_scene,@"settings"));
                BOOL accepted=route==MWNativeRouteDeactivate ||
                    ([current isKindOfClass:NSNumber.class] && ![current boolValue]);
                MWLog(@"native_handoff.background_acknowledged",@{@"scene":session.sceneIdentifier,@"route":@(route),
                    @"foreground":current,@"accepted":@(accepted)});
                if(accepted && MWNativeHandoffDeactivated(&session->_nativeHandoff,generation))
                    MWLog(@"native_handoff.deactivated",@{@"scene":session.sceneIdentifier,@"route":@(route)});
            });
        };
        if(route==MWNativeRouteDeactivate) {
            ((void(*)(id,SEL,id))objc_msgSend)(_scene,NSSelectorFromString(@"deactivate:"),[acknowledged copy]);
        } else {
            id settings=[MWRuntimeObjectValue(_scene,@"settings") mutableCopy];
            SEL setter=NSSelectorFromString(@"setForeground:");
            if(!MWGuestMethod(settings,setter,'v',"B") && !MWGuestMethod(settings,setter,'v',"c"))
                @throw [NSException exceptionWithName:@"MWSceneSettingsABI" reason:@"foreground setter unavailable" userInfo:nil];
            ((void(*)(id,SEL,BOOL))objc_msgSend)(settings,setter,NO);
            ((void(*)(id,SEL,id,id,id))objc_msgSend)(_scene,
                NSSelectorFromString(@"updateSettings:withTransitionContext:completion:"),settings,nil,[acknowledged copy]);
        }
    } @catch(NSException *exception) {
        MWLog(@"native_handoff.transition_failed",@{@"scene":self.sceneIdentifier,@"route":@(route),@"exception":exception.name ?: @"unknown"});
        [self finishNativeHandoff:MWError(64,@"场景交接失败，已结束小窗；请从主屏幕打开原应用。")]; return;
    }
    [self pollNativeHandoff:generation];
}
- (void)pollNativeHandoff:(uint64_t)generation {
    if(!_nativeCompletion) return;
    MWNativeAction action=MWNativeHandoffObserve(&_nativeHandoff,generation,NSProcessInfo.processInfo.systemUptime);
    if(action==MWNativeAbort) {
        [self finishNativeHandoff:MWError(65,@"场景交接超时，已结束小窗；请从主屏幕打开原应用。")]; return;
    }
    if(action==MWNativeRelease) {
        BOOL released=[self tearDown];
        MWNativeAction result=MWNativeHandoffReleased(&_nativeHandoff,generation,released);
        MWLog(@"native_handoff.released",@{@"bundle":self.bundleIdentifier,@"localReleaseConfirmed":@(released)});
        [self finishNativeHandoff:result==MWNativeOpen ? nil :
            MWError(66,@"小窗未能完全释放，未打开原应用。请导出诊断并重启初春星河。")];
        return;
    }
    if(action!=MWNativeWait) return;
    __weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.05*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        [weakSelf pollNativeHandoff:generation];
    });
}
- (void)finishNativeHandoff:(NSError *)error {
    void (^completion)(NSError *)=_nativeCompletion; _nativeCompletion=nil;
    MWLog(@"native_handoff.finished",@{@"bundle":self.bundleIdentifier,@"error":MWErrorFields(error)});
    [self close];
    if(completion) completion(error);
}
- (BOOL)tearDown {
    BOOL released=YES;
    [[MWWorkspaceHost sharedHost] unregisterSession:self bundleIdentifier:self.bundleIdentifier];
    [_backgroundLease invalidate]; _backgroundLease=nil; _keepAliveRequested=NO;
    [MWKeyboardFocus.shared unregisterGuest:self.sceneIdentifier];
    if([MWKeyboardFocus.shared hasPendingCleanup]) released=NO;
    if(_observingInput) {
        @try {
            ((void(*)(id,SEL,id))objc_msgSend)(_scene,NSSelectorFromString(@"removeObserver:"),self);
        } @catch(NSException *exception) { MWLog(@"keyboard.guest_observer_cleanup_failed",@{@"scene":self.sceneIdentifier}); }
        _observingInput=NO;
    }
    if(_monitor) { dispatch_source_cancel(_monitor); _monitor=nil; }
    @try { [_transaction setCompletionBlock:nil]; } @catch(NSException *exception) { (void)exception; }
    _transaction=nil;
    @try { [_presenter deactivate]; } @catch(NSException *exception) { released=NO; }
    @try { [_presenter invalidate]; } @catch(NSException *exception) { released=NO; }
    _presenter=nil;
    if(_scene) {
        @try {
            id manager=[PrivClass(FBSceneManager) sharedInstance];
            [manager destroyScene:self.sceneIdentifier withTransitionContext:nil];
            SEL lookup=NSSelectorFromString(@"sceneWithIdentifier:");
            // A returned destroy request alone is not a handoff guarantee.
            if(!MWGuestMethod(manager,lookup,'@',"@") ||
               ((id(*)(id,SEL,id))objc_msgSend)(manager,lookup,self.sceneIdentifier)) released=NO;
        }
        @catch(NSException *exception) {
            released=NO;
            MWLog(@"guest.cleanup_failed",@{@"scene":self.sceneIdentifier,@"reason":exception.reason ?: @"unknown"});
        }
    }
    _scene=nil; _process=nil; _workspace=nil; _launchIdentity=nil;
    [_inputEnvironment invalidate]; _inputEnvironment=nil;
    _cleanupFailed=_cleanupFailed || !released;
    return !_cleanupFailed;
}

- (void)dealloc { [self tearDown]; }
@end
