// SPDX-License-Identifier: Apache-2.0
#import "MWWorkspaceHost.h"
#import "MWPrivate.h"
#import "MWRuntimeDiagnostics.h"
#import "../Diagnostics/MWDiagnostics.h"
#import "../Core/MWRuntimeTypes.h"
#import <objc/runtime.h>
#import <objc/message.h>

@interface MWWorkspaceHost ()
@property(nonatomic,strong) NSMapTable<NSString *,id<MWWorkspaceSceneRequestHandling>> *sessions;
@property(nonatomic,assign) BOOL installed;
@end

static BOOL (*MWOriginalBootstrapWithDelegate)(id,SEL,id)=NULL;
static void (*MWOriginalHandshakeWithRemnants)(id,SEL,id)=NULL;
static char MWWorkspaceHostAssociationKey;

static void MWSetIvarBoolean(NSMutableDictionary *values,id object,const char *name,NSString *key) {
    @try {
        Ivar ivar=class_getInstanceVariable(object_getClass(object),name);
        if(!ivar) return;
        BOOL value=*(BOOL *)((char *)(__bridge void *)object+ivar_getOffset(ivar));
        values[key]=@(value);
    } @catch(NSException *exception) { (void)exception; }
}
static void MWSetIvarObjectDescription(NSMutableDictionary *values,id object,const char *name,NSString *key) {
    @try {
        Ivar ivar=class_getInstanceVariable(object_getClass(object),name);
        if(!ivar) return;
        id value=object_getIvar(object,ivar);
        if(!value) { values[key]=@"nil"; return; }
        if([value isKindOfClass:NSArray.class] || [value isKindOfClass:NSDictionary.class])
            values[key]=@([value count]);
        else values[key]=NSStringFromClass([value class]);
    } @catch(NSException *exception) { (void)exception; }
}
static void MWSetIvarKeys(NSMutableDictionary *values,id object,const char *name,NSString *key) {
    @try {
        Ivar ivar=class_getInstanceVariable(object_getClass(object),name);
        if(!ivar) return;
        id value=object_getIvar(object,ivar);
        if([value isKindOfClass:NSDictionary.class]) values[key]=[[value allKeys] copy];
        else if([value isKindOfClass:NSArray.class]) values[key]=[value copy];
        else if(value) values[key]=NSStringFromClass([value class]);
    } @catch(NSException *exception) { (void)exception; }
}

NSDictionary *MWWorkspaceSnapshot(id workspace) {
    if(!workspace) return @{@"present":@NO};
    NSMutableDictionary *values=[NSMutableDictionary dictionaryWithObject:@YES forKey:@"present"];
    @try {
        values[@"class"]=NSStringFromClass([workspace class]);
        MWSetIvarBoolean(values,workspace,"_shouldInjectEndpoint",@"shouldInjectEndpoint");
        MWSetIvarBoolean(values,workspace,"_lock_didReceiveHandshake",@"didReceiveHandshake");
        MWSetIvarBoolean(values,workspace,"_lock_invalidated",@"invalidated");
        MWSetIvarObjectDescription(values,workspace,"_lock_connection",@"connection");
        MWSetIvarObjectDescription(values,workspace,"_lock_eventDispatcher",@"eventDispatcher");
        MWSetIvarObjectDescription(values,workspace,"_workspaceServiceInjector",@"serviceInjector");
        MWSetIvarKeys(values,workspace,"_lock_identifierToSceneMap",@"sceneKeys");
        MWSetIvarKeys(values,workspace,"_lock_pendedRequests",@"pendedRequests");
        MWSetIvarObjectDescription(values,workspace,"_lock_waitForConnectBlocks",@"waitForConnectBlocks");
        id sceneMap=MWRuntimeIvarObject(workspace,"_lock_identifierToSceneMap");
        if([sceneMap isKindOfClass:NSDictionary.class]) {
            NSMutableArray *sceneHosts=[NSMutableArray array];
            for(id key in sceneMap) {
                NSMutableDictionary *host=[MWWorkspaceSceneSnapshot(sceneMap[key]) mutableCopy];
                host[@"identifier"]=key;
                [sceneHosts addObject:[host copy]];
                if(sceneHosts.count>=4) break;
            }
            values[@"sceneHosts"]=[sceneHosts copy];
        }
        id process=MWRuntimeObjectValue(workspace,@"process");
        values[@"pid"]=MWRuntimeIntegerValue(process,@"pid");
        values[@"bundle"]=MWRuntimeObjectValue(process,@"bundleIdentifier") ?: @"none";
        id delegate=MWRuntimeObjectValue(workspace,@"delegate");
        values[@"delegate"]=delegate ? NSStringFromClass([delegate class]) : @"nil";
    } @catch(NSException *exception) {
        values[@"exception"]=exception.reason ?: @"unknown";
    }
    return [values copy];
}

NSDictionary *MWWorkspaceSceneSnapshot(id sceneHost) {
    if(!sceneHost) return @{@"present":@NO};
    NSMutableDictionary *values=[NSMutableDictionary dictionaryWithObject:@YES forKey:@"present"];
    @try {
        values[@"class"]=NSStringFromClass([sceneHost class]);
        MWSetIvarBoolean(values,sceneHost,"_lock_sentSceneCreate",@"sentSceneCreate");
        MWSetIvarBoolean(values,sceneHost,"_fromRemnant",@"fromRemnant");
        MWSetIvarBoolean(values,sceneHost,"_lock_invalidated",@"lockInvalidated");
        MWSetIvarBoolean(values,sceneHost,"_queue_invalidated",@"queueInvalidated");
        MWSetIvarBoolean(values,sceneHost,"_queue_sentInvalidation",@"queueSentInvalidation");
        MWSetIvarBoolean(values,sceneHost,"_queue_activityMode",@"activityMode");
        MWSetIvarObjectDescription(values,sceneHost,"_lock_sceneCreatedBlocks",@"sceneCreatedBlocks");
        MWSetIvarObjectDescription(values,sceneHost,"_agentSessions",@"agentSessions");
        MWSetIvarObjectDescription(values,sceneHost,"_hostAgent",@"hostAgent");
        Ivar lifecycleIvar=class_getInstanceVariable(object_getClass(sceneHost),"_lock_lifecycleState");
        if(lifecycleIvar) values[@"lifecycleState"]=@(*(unsigned char *)((char *)(__bridge void *)sceneHost+ivar_getOffset(lifecycleIvar)));
        Ivar assertionIvar=class_getInstanceVariable(object_getClass(sceneHost),"_queue_assertionState");
        if(assertionIvar) values[@"assertionState"]=@(*(unsigned char *)((char *)(__bridge void *)sceneHost+ivar_getOffset(assertionIvar)));
        Ivar inFlightLifecycle=class_getInstanceVariable(object_getClass(sceneHost),"_queue_inFlightLifecycleEvents");
        if(inFlightLifecycle) values[@"inFlightLifecycleEvents"]=@(*(unsigned long long *)((char *)(__bridge void *)sceneHost+ivar_getOffset(inFlightLifecycle)));
        Ivar inFlightUpdate=class_getInstanceVariable(object_getClass(sceneHost),"_queue_inFlightUpdateEvents");
        if(inFlightUpdate) values[@"inFlightUpdateEvents"]=@(*(unsigned long long *)((char *)(__bridge void *)sceneHost+ivar_getOffset(inFlightUpdate)));
        Ivar hostIvar=class_getInstanceVariable(object_getClass(sceneHost),"_host");
        if(hostIvar) { id host=object_getIvar(sceneHost,hostIvar); values[@"host"]=host ? NSStringFromClass([host class]) : @"nil"; }
    } @catch(NSException *exception) {
        values[@"exception"]=exception.reason ?: @"unknown";
    }
    return [values copy];
}

NSDictionary *MWSceneManagerSnapshot(void) {
    NSMutableDictionary *result=[NSMutableDictionary dictionary];
    @try {
        id manager=[PrivClass(FBSceneManager) sharedInstance];
        NSMutableArray *identifiers=[NSMutableArray array];
        SEL selector=NSSelectorFromString(@"enumerateScenesWithBlock:");
        if(manager && [manager respondsToSelector:selector]) {
            void (^visit)(id)=^(id scene) {
                id identifier=MWRuntimeObjectValue(scene,@"identifier");
                if([identifier isKindOfClass:NSString.class]) [identifiers addObject:identifier];
            };
            ((void(*)(id,SEL,id))objc_msgSend)(manager,selector,[visit copy]);
        }
        result[@"scenes"]=[identifiers copy];
        result[@"count"]=@(identifiers.count);
    } @catch(NSException *exception) {
        result[@"exception"]=exception.reason ?: @"unknown";
    }
    return [result copy];
}

static void MWWorkspaceHostHandshakeWithRemnants(id workspace,SEL _cmd,id remnants) {
    if(MWOriginalHandshakeWithRemnants) MWOriginalHandshakeWithRemnants(workspace,_cmd,remnants);
    @try {
        id process=MWRuntimeObjectValue(workspace,@"process");
        NSString *bundle=MWRuntimeObjectValue(process,@"bundleIdentifier");
        MWLog(@"guest.workspace_handshake_completed",@{@"bundle":bundle ?: @"none",@"workspace":MWWorkspaceSnapshot(workspace)});
        if(![bundle isKindOfClass:NSString.class] || !bundle.length) return;
        dispatch_async(dispatch_get_main_queue(),^{
            id<MWWorkspaceSceneRequestHandling> session=[[MWWorkspaceHost sharedHost] sessionForBundleIdentifier:bundle];
            if([session respondsToSelector:@selector(workspaceDidCompleteHandshake:)])
                [(id)session workspaceDidCompleteHandshake:workspace];
        });
    } @catch(NSException *exception) {
        MWLog(@"guest.workspace_handshake_failed",@{@"reason":exception.reason ?: @"unknown"});
    }
}

static BOOL MWWorkspaceHostBootstrapWithDelegate(id process,SEL _cmd,id delegate) {
    @try {
        [[MWWorkspaceHost sharedHost] attachToProcess:process reason:@"bootstrap"];
    } @catch(NSException *exception) { (void)exception; }
    return MWOriginalBootstrapWithDelegate ? MWOriginalBootstrapWithDelegate(process,_cmd,delegate) : NO;
}

@implementation MWWorkspaceHost
+ (instancetype)sharedHost {
    static MWWorkspaceHost *host;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{ host=[self new]; host.sessions=[NSMapTable strongToWeakObjectsMapTable]; });
    return host;
}
- (void)install {
    if(self.installed) return;
    self.installed=YES;
    Class processClass=NSClassFromString(@"FBProcess");
    SEL selector=NSSelectorFromString(@"bootstrapWithDelegate:");
    Method method=processClass ? class_getInstanceMethod(processClass,selector) : NULL;
    if(method) {
        MWOriginalBootstrapWithDelegate=(BOOL(*)(id,SEL,id))method_getImplementation(method);
        method_setImplementation(method,(IMP)MWWorkspaceHostBootstrapWithDelegate);
        MWLog(@"guest.workspace_bridge_installed",@{@"class":NSStringFromClass(processClass),@"selector":NSStringFromSelector(selector)});
    } else {
        MWLog(@"guest.workspace_bridge_unavailable",@{@"class":processClass ? NSStringFromClass(processClass) : @"none",
            @"selector":NSStringFromSelector(selector)});
    }
    Class workspaceClass=NSClassFromString(@"FBWorkspace");
    SEL handshake=NSSelectorFromString(@"handshakeWithRemnants:");
    Method handshakeMethod=workspaceClass ? class_getInstanceMethod(workspaceClass,handshake) : NULL;
    if(handshakeMethod) {
        MWOriginalHandshakeWithRemnants=(void(*)(id,SEL,id))method_getImplementation(handshakeMethod);
        method_setImplementation(handshakeMethod,(IMP)MWWorkspaceHostHandshakeWithRemnants);
        MWLog(@"guest.workspace_handshake_bridge_installed",@{@"class":NSStringFromClass(workspaceClass)});
    } else {
        MWLog(@"guest.workspace_handshake_bridge_unavailable",@{@"class":workspaceClass ? NSStringFromClass(workspaceClass) : @"none"});
    }
}
- (void)registerSession:(id<MWWorkspaceSceneRequestHandling>)session bundleIdentifier:(NSString *)bundleIdentifier {
    [self install];
    if(session && bundleIdentifier.length) [self.sessions setObject:session forKey:bundleIdentifier];
    MWLog(@"guest.workspace_session_registered",@{@"bundle":bundleIdentifier ?: @"none",@"sessions":@(self.sessions.count)});
}
- (void)unregisterSession:(id<MWWorkspaceSceneRequestHandling>)session bundleIdentifier:(NSString *)bundleIdentifier {
    if(!session || !bundleIdentifier.length) return;
    id<MWWorkspaceSceneRequestHandling> current=[self.sessions objectForKey:bundleIdentifier];
    if(current==session) [self.sessions removeObjectForKey:bundleIdentifier];
}
- (id<MWWorkspaceSceneRequestHandling>)sessionForBundleIdentifier:(NSString *)bundleIdentifier {
    return bundleIdentifier.length ? [self.sessions objectForKey:bundleIdentifier] : nil;
}
- (BOOL)attachToProcess:(id)process reason:(NSString *)reason {
    if(!process) return NO;
    @try {
        id current=MWRuntimeObjectValue(process,@"isCurrentProcess");
        if([current isKindOfClass:NSNumber.class] && [current boolValue]) return NO;
        id bundle=MWRuntimeObjectValue(process,@"bundleIdentifier");
        if([bundle isKindOfClass:NSString.class] && [bundle isEqualToString:NSBundle.mainBundle.bundleIdentifier]) return NO;
        id workspace=MWRuntimeObjectValue(process,@"workspace");
        if(!workspace) workspace=[process valueForKey:@"workspace"];
        if(!workspace) {
            MWLog(@"guest.workspace_delegate_missing",@{@"bundle":bundle ?: @"none",@"reason":reason ?: @"unknown"});
            return NO;
        }
        if(objc_getAssociatedObject(workspace,&MWWorkspaceHostAssociationKey)==self) return YES;
        if([workspace respondsToSelector:NSSelectorFromString(@"setDelegate:")]) {
            ((void(*)(id,SEL,id))objc_msgSend)(workspace,NSSelectorFromString(@"setDelegate:"),self);
            objc_setAssociatedObject(workspace,&MWWorkspaceHostAssociationKey,self,OBJC_ASSOCIATION_ASSIGN);
            MWLog(@"guest.workspace_delegate_set",@{@"bundle":bundle ?: @"none",@"reason":reason ?: @"unknown",
                @"workspace":MWWorkspaceSnapshot(workspace)});
            return YES;
        }
        MWLog(@"guest.workspace_delegate_setter_missing",@{@"bundle":bundle ?: @"none",@"reason":reason ?: @"unknown"});
    } @catch(NSException *exception) {
        MWLog(@"guest.workspace_delegate_failed",@{@"reason":exception.reason ?: @"unknown"});
    }
    return NO;
}

// FBWorkspaceDelegate (iOS 15). The guest's UIKit asks its workspace to create
// a scene when its Info.plist has no UIApplicationSceneManifest.
- (void)workspace:(id)workspace didReceiveSceneRequestWithOptions:(id)options completion:(void (^)(id,NSError *))completion {
    void (^reply)(id,NSError *)=[completion copy];
    id process=MWRuntimeObjectValue(workspace,@"process");
    NSString *bundle=MWRuntimeObjectValue(process,@"bundleIdentifier");
    NSString *identifier=MWRuntimeObjectValue(options,@"identifier");
    id specification=MWRuntimeObjectValue(options,@"specification");
    id clientSettings=MWRuntimeObjectValue(options,@"initialClientSettings");
    MWLog(@"guest.workspace_scene_request_received",@{@"bundle":bundle ?: @"none",@"identifier":identifier ?: @"nil",
        @"optionsClass":options ? NSStringFromClass([options class]) : @"nil",
        @"specificationClass":specification ? NSStringFromClass([specification class]) : @"nil",
        @"clientSettingsClass":clientSettings ? NSStringFromClass([clientSettings class]) : @"nil",
        @"workspace":MWWorkspaceSnapshot(workspace)});
    dispatch_async(dispatch_get_main_queue(),^{
        id<MWWorkspaceSceneRequestHandling> session=bundle.length ? [self.sessions objectForKey:bundle] : nil;
        if(!session) {
            MWLog(@"guest.workspace_scene_request_orphan",@{@"bundle":bundle ?: @"none",@"identifier":identifier ?: @"nil"});
            if(reply) reply(nil,MWError(79,@"没有对应的小窗会话来接收场景请求。"));
            return;
        }
        [session handleWorkspaceSceneRequest:options completion:^(id scene,NSError *error) {
            MWLog(@"guest.workspace_scene_response",@{@"bundle":bundle ?: @"none",@"identifier":identifier ?: @"nil",
                @"scene":scene ? MWRuntimeObjectValue(scene,@"identifier") ?: @"unknown" : @"nil",@"error":MWErrorFields(error)});
            if(reply) reply(scene,error);
        }];
    });
}
- (id)sceneManager:(id)manager didReceiveSceneRequestWithOptions:(id)options fromProcess:(id)process completion:(void (^)(id,NSError *))completion {
    // iOS 16+ may route through FBSceneManagerObserver instead of the
    // FBWorkspaceDelegate. Keep the same behavior if that path is used.
    [self workspace:MWRuntimeObjectValue(process,@"workspace") didReceiveSceneRequestWithOptions:options completion:completion];
    return nil;
}
@end
