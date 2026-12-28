#!/bin/zsh
# Usage: build.sh <baseline|optimized> <sim|device> <work-dir> [baseline-git-ref]
# Copies app sources plus the harness into a throwaway project. Never touches the real app or its data.
set -euo pipefail
variant=$1 kind=$2 work=${3:A} ref=${4:-993a5bc}
here=${0:A:h} repo=${0:A:h:h}
p=$work/$variant; mkdir -p $p; rm -rf $p/Sources; mkdir -p $p/Sources $p/Bench.xcodeproj
if [[ $variant == baseline ]]; then git -C $repo archive $ref DriverStats | tar -x -C $p/Sources; else cp -R $repo/DriverStats $p/Sources/; fi
rm -f $p/Sources/DriverStats/DriverStatsApp.swift
# Benchmarks call view and helper types the app keeps file-private.
find $p/Sources -name '*.swift' -print0 | xargs -0 sed -i '' -E 's/^(    )?(@MainActor )?private (nonisolated )?(struct|enum|func|final class|actor)/\1\2\3\4/'
cp $here/Harness/*.swift $here/scenarios.json $p/Sources/; cp $here/Adapters/${(C)variant}.swift $p/Sources/Adapter.swift
cat > $p/Bench.xcodeproj/project.pbxproj <<P
// !\$*UTF8*\$!
{ archiveVersion = 1; objectVersion = 77; rootObject = A0; classes = {}; objects = {
A0 = {isa = PBXProject; buildConfigurationList = A1; mainGroup = A2; targets = (A3); compatibilityVersion = "Xcode 16.0"; developmentRegion = en; knownRegions = (en, Base); };
A2 = {isa = PBXGroup; children = (A4, A5); sourceTree = "<group>"; };
A4 = {isa = PBXFileSystemSynchronizedRootGroup; path = Sources; sourceTree = "<group>"; };
A5 = {isa = PBXFileReference; explicitFileType = wrapper.application; path = Bench.app; sourceTree = BUILT_PRODUCTS_DIR; };
A3 = {isa = PBXNativeTarget; name = Bench; productName = Bench; productType = "com.apple.product-type.application"; productReference = A5; buildConfigurationList = A6; buildPhases = (A7, A8); buildRules = (); dependencies = (); fileSystemSynchronizedGroups = (A4); };
A7 = {isa = PBXSourcesBuildPhase; files = (); }; A8 = {isa = PBXResourcesBuildPhase; files = (); };
A1 = {isa = XCConfigurationList; buildConfigurations = (A9); defaultConfigurationName = Release; };
A6 = {isa = XCConfigurationList; buildConfigurations = (AA); defaultConfigurationName = Release; };
A9 = {isa = XCBuildConfiguration; name = Release; buildSettings = { SDKROOT = iphoneos; SWIFT_COMPILATION_MODE = wholemodule; ENABLE_USER_SCRIPT_SANDBOXING = YES; }; };
AA = {isa = XCBuildConfiguration; name = Release; buildSettings = { PRODUCT_BUNDLE_IDENTIFIER = dev.PierceOxley.SwitchbackBench; PRODUCT_NAME = Bench; DEVELOPMENT_TEAM = 7WCH78FX92; CODE_SIGN_STYLE = Automatic; GENERATE_INFOPLIST_FILE = YES; INFOPLIST_KEY_CFBundleDisplayName = "SB Bench"; INFOPLIST_KEY_UILaunchScreen_Generation = YES; INFOPLIST_KEY_UIApplicationSceneManifest_Generation = YES; IPHONEOS_DEPLOYMENT_TARGET = 26.1; TARGETED_DEVICE_FAMILY = 1; SWIFT_VERSION = 5.0; SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor; SWIFT_APPROACHABLE_CONCURRENCY = YES; SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY = YES; CURRENT_PROJECT_VERSION = 1; MARKETING_VERSION = 1.0; }; };
}; }
P
if [[ $kind == sim ]]; then dest='generic/platform=iOS Simulator'; extra=(CODE_SIGNING_ALLOWED=NO ARCHS=arm64); else dest='generic/platform=iOS'; extra=(-allowProvisioningUpdates); fi
xcodebuild -project $p/Bench.xcodeproj -scheme Bench -configuration Release -destination $dest -derivedDataPath $p/dd-$kind build $extra > $p/build-$kind.log 2>&1 || { grep -E "error:|error " $p/build-$kind.log | sort -u | head -25; exit 1; }
find $p/dd-$kind/Build/Products -maxdepth 2 -name Bench.app
