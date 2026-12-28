// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol MWWorkspaceSceneRequestHandling <NSObject>
// Called on the main queue. The completion may be invoked asynchronously.
- (void)handleWorkspaceSceneRequest:(id)options completion:(void (^)(id _Nullable scene, NSError * _Nullable error))completion;
@optional
- (void)workspaceDidCompleteHandshake:(id)workspace;
@end

/// Bridges guest FBWorkspace scene requests to the HaruGalaxy scene session.
/// Apps without a UIApplicationSceneManifest (870, many older UIKit apps) do
/// not wait for a host-precreated FBScene: their UIKit asks the FrontBoard
/// workspace for one after launch. In a normal app that workspace belongs to
/// SpringBoard and has SBSceneManagerCoordinator as its delegate. In HaruGalaxy
/// the FBProcess/FBWorkspace lives in our process, so without a delegate those
/// requests were rejected and the guest stayed alive without ever attaching a
/// layer (white window with working title bar).
@interface MWWorkspaceHost : NSObject
+ (instancetype)sharedHost;
- (void)install;
- (void)registerSession:(id<MWWorkspaceSceneRequestHandling>)session bundleIdentifier:(NSString *)bundleIdentifier;
- (void)unregisterSession:(id<MWWorkspaceSceneRequestHandling>)session bundleIdentifier:(NSString *)bundleIdentifier;
- (BOOL)attachToProcess:(id)process reason:(NSString *)reason;
- (nullable id<MWWorkspaceSceneRequestHandling>)sessionForBundleIdentifier:(NSString *)bundleIdentifier;
@end

FOUNDATION_EXPORT NSDictionary *MWWorkspaceSnapshot(id _Nullable workspace);
FOUNDATION_EXPORT NSDictionary *MWWorkspaceSceneSnapshot(id _Nullable sceneHost);
FOUNDATION_EXPORT NSDictionary *MWSceneManagerSnapshot(void);

NS_ASSUME_NONNULL_END
