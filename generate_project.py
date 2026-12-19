#!/usr/bin/env python3
"""Generates Z30Monitor.xcodeproj/project.pbxproj (JSON, objectVersion 77) with deterministic IDs.

No external tooling (xcodegen/XcodeGen) is required; rerun after adding/removing source files.
Usage: python3 generate_project.py
"""
import hashlib
import json
import os

ROOT = os.path.dirname(os.path.abspath(__file__))
APP = os.path.join(ROOT, "Z30Monitor")
PROJ_DIR = os.path.join(ROOT, "Z30Monitor.xcodeproj")
PRODUCT_NAME = "Z30Monitor"
BUNDLE_ID = "dev.local.z30monitor.ios"


def ident(key: str) -> str:
    return hashlib.sha1(key.encode()).hexdigest()[:24].upper()


def rel(path: str) -> str:
    return os.path.relpath(path, ROOT)


def collect(base: str, exts, skip=()):
    out = []
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = [d for d in dirnames if d not in skip]
        for f in sorted(filenames):
            if os.path.splitext(f)[1] in exts:
                out.append(os.path.join(dirpath, f))
    return out


swift_files = collect(APP, {".swift"}, skip={"Resources"})
metal_files = collect(APP, {".metal"}, skip={"Resources"})
lut_files = collect(os.path.join(APP, "Resources", "LUTs"), {".cube", ".txt"})
flat_resources = [
    (os.path.join(APP, "Resources", "monitor_standby.jpg"), "image.jpeg"),
    (os.path.join(APP, "Resources", "Assets.xcassets"), "folder.assetcatalog"),
]

objects = {}


def add(obj_id, obj):
    assert obj_id not in objects, obj_id
    objects[obj_id] = obj


def bucket(path):
    if "/Core/" in path: return "Core"
    if "/Transport/" in path: return "Transport"
    if "/Rendering/" in path: return "Rendering"
    return "UI"


# ---- file references + build files
source_build, resource_build = [], []
group_children = {"Core": [], "Transport": [], "Rendering": [], "UI": [], "LUTs": [], "Resources": []}
for p in swift_files + metal_files:
    r = rel(p)
    rid, bid = ident("ref:" + r), ident("build:" + r)
    if r.endswith(".metal"):
        # Runtime-compiled shader: bundle it as a resource (see MonitorRenderer.init).
        # "text" bypasses Xcode's built-in *.metal build rule (which needs the Metal toolchain).
        add(rid, {"isa": "PBXFileReference", "lastKnownFileType": "text", "path": r, "sourceTree": "<group>"})
        add(bid, {"isa": "PBXBuildFile", "fileRef": rid})
        resource_build.append(bid)
    else:
        add(rid, {"isa": "PBXFileReference", "lastKnownFileType": "sourcecode.swift", "path": r, "sourceTree": "<group>"})
        add(bid, {"isa": "PBXBuildFile", "fileRef": rid})
        source_build.append(bid)
    group_children[bucket(r)].append(rid)
for p in lut_files:
    r = rel(p)
    rid, bid = ident("ref:" + r), ident("build:" + r)
    add(rid, {"isa": "PBXFileReference", "lastKnownFileType": "text" if r.endswith(".txt") else "file.cube", "path": r, "sourceTree": "<group>"})
    add(bid, {"isa": "PBXBuildFile", "fileRef": rid, "settings": {"ATTRIBUTES": ["CodeSignOnCopy"]}})
    resource_build.append(bid)
    group_children["LUTs"].append(rid)
for p, ftype in flat_resources:
    r = rel(p)
    rid, bid = ident("ref:" + r), ident("build:" + r)
    add(rid, {"isa": "PBXFileReference", "lastKnownFileType": ftype, "path": r, "sourceTree": "<group>"})
    add(bid, {"isa": "PBXBuildFile", "fileRef": rid})
    resource_build.append(bid)
    group_children["Resources"].append(rid)

info_rid = ident("ref:Info.plist")
add(info_rid, {"isa": "PBXFileReference", "lastKnownFileType": "text.plist.xml", "path": "Z30Monitor/Info.plist", "sourceTree": "<group>"})

frameworks = ["ImageCaptureCore.framework", "Metal.framework", "MetalKit.framework"]
fw_build = []
for name in frameworks:
    rid, bid = ident("ref:" + name), ident("build:" + name)
    add(rid, {"isa": "PBXFileReference", "lastKnownFileType": "wrapper.framework", "name": name,
              "path": "System/Library/Frameworks/" + name, "sourceTree": "SDKROOT"})
    add(bid, {"isa": "PBXBuildFile", "fileRef": rid})
    fw_build.append(bid)

# ---- groups
g_core, g_transport, g_rendering, g_ui, g_luts, g_res, g_fw, g_products, g_main = (
    ident("group:" + n) for n in ("Core", "Transport", "Rendering", "UI", "LUTs", "Resources", "Frameworks", "Products", "main"))
add(g_core, {"isa": "PBXGroup", "children": group_children["Core"], "name": "Core", "sourceTree": "<group>"})
add(g_transport, {"isa": "PBXGroup", "children": group_children["Transport"], "name": "Transport", "sourceTree": "<group>"})
add(g_rendering, {"isa": "PBXGroup", "children": group_children["Rendering"], "name": "Rendering", "sourceTree": "<group>"})
add(g_ui, {"isa": "PBXGroup", "children": group_children["UI"], "name": "UI", "sourceTree": "<group>"})
add(g_luts, {"isa": "PBXGroup", "children": group_children["LUTs"], "name": "LUTs", "sourceTree": "<group>"})
add(g_res, {"isa": "PBXGroup", "children": [g_luts] + group_children["Resources"], "name": "Resources", "sourceTree": "<group>"})
add(g_fw, {"isa": "PBXGroup", "children": [ident("ref:" + n) for n in frameworks], "name": "Frameworks", "sourceTree": "<group>"})

app_product = ident("product:app")
add(app_product, {"isa": "PBXFileReference", "explicitFileType": "wrapper.application", "includeInIndex": 0,
                  "path": PRODUCT_NAME + ".app", "sourceTree": "BUILT_PRODUCTS_DIR"})
add(g_products, {"isa": "PBXGroup", "children": [app_product], "name": "Products", "sourceTree": "<group>"})
add(g_main, {"isa": "PBXGroup", "children": [info_rid, g_core, g_transport, g_rendering, g_ui, g_res, g_fw, g_products], "sourceTree": "<group>"})

# ---- build phases
ph_sources, ph_frameworks, ph_resources = ident("phase:sources"), ident("phase:frameworks"), ident("phase:resources")
add(ph_sources, {"isa": "PBXSourcesBuildPhase", "buildActionMask": 2147483647, "files": source_build, "runOnlyForDeploymentPostprocessing": 0})
add(ph_frameworks, {"isa": "PBXFrameworksBuildPhase", "buildActionMask": 2147483647, "files": fw_build, "runOnlyForDeploymentPostprocessing": 0})
add(ph_resources, {"isa": "PBXResourcesBuildPhase", "buildActionMask": 2147483647, "files": resource_build, "runOnlyForDeploymentPostprocessing": 0})

# ---- configs
common_app = {
    "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
    "CODE_SIGN_STYLE": "Automatic",
    "CURRENT_PROJECT_VERSION": "19",
    "DEVELOPMENT_TEAM": "",
    "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "Z30Monitor/Info.plist",
    "IPHONEOS_DEPLOYMENT_TARGET": "16.0",
    "MARKETING_VERSION": "1.0.21",
    "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID,
    "PRODUCT_NAME": "$(TARGET_NAME)",
    "SWIFT_EMIT_LOC_STRINGS": "YES",
    "SWIFT_VERSION": "5.0",
    "TARGETED_DEVICE_FAMILY": "1,2",
    "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
    "ENABLE_PREVIEWS": "YES",
    "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
    "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
}
common_project = {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "ENABLE_STRICT_OBJC_MSGSEND": "YES",
    "ENABLE_TESTABILITY": "YES",
    "GCC_NO_COMMON_BLOCKS": "YES",
    "SDKROOT": "iphoneos",
    "SWIFT_STRICT_CONCURRENCY": "minimal",
}
configs = {
    "app:Debug": ("Debug", dict(common_app, SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG", SWIFT_OPTIMIZATION_LEVEL="-Onone",
                                SWIFT_COMPILATION_MODE="singlefile", DEBUG_INFORMATION_FORMAT="dwarf", ONLY_ACTIVE_ARCH="YES")),
    "app:Release": ("Release", dict(common_app, SWIFT_OPTIMIZATION_LEVEL="-O", SWIFT_COMPILATION_MODE="wholemodule",
                                    DEBUG_INFORMATION_FORMAT="dwarf-with-dsym", VALIDATE_PRODUCT="YES")),
    "project:Debug": ("Debug", dict(common_project, ONLY_ACTIVE_ARCH="YES", SWIFT_OPTIMIZATION_LEVEL="-Onone")),
    "project:Release": ("Release", dict(common_project, SWIFT_COMPILATION_MODE="wholemodule", SWIFT_OPTIMIZATION_LEVEL="-O", VALIDATE_PRODUCT="YES")),
}
cfg_ids = {}
for key, (name, settings) in configs.items():
    cid = ident("config:" + key)
    cfg_ids[key] = cid
    add(cid, {"isa": "XCBuildConfiguration", "buildSettings": settings, "name": name})

list_app, list_project = ident("configList:app"), ident("configList:project")
add(list_app, {"isa": "XCConfigurationList", "buildConfigurations": [cfg_ids["app:Debug"], cfg_ids["app:Release"]],
               "defaultConfigurationIsVisible": 0, "defaultConfigurationName": "Release"})
add(list_project, {"isa": "XCConfigurationList", "buildConfigurations": [cfg_ids["project:Debug"], cfg_ids["project:Release"]],
                   "defaultConfigurationIsVisible": 0, "defaultConfigurationName": "Release"})

# ---- target + project
target_id = ident("target:app")
add(target_id, {
    "isa": "PBXNativeTarget",
    "buildConfigurationList": list_app,
    "buildPhases": [ph_sources, ph_frameworks, ph_resources],
    "buildRules": [],
    "dependencies": [],
    "name": PRODUCT_NAME,
    "productName": PRODUCT_NAME,
    "productReference": app_product,
    "productType": "com.apple.product-type.application",
})
project_id = ident("PBXProject")
add(project_id, {
    "isa": "PBXProject",
    "attributes": {"BuildIndependentTargetsInParallel": 1, "LastUpgradeCheck": "1500",
                   "TargetAttributes": {target_id: {"CreatedOnToolsVersion": "15.0"}}},
    "buildConfigurationList": list_project,
    "compatibilityVersion": "Xcode 15.0",
    "developmentRegion": "en",
    "hasScannedForEncodings": 0,
    "knownRegions": ["en", "zh_Hans"],
    "mainGroup": g_main,
    "productRefGroup": g_products,
    "projectDirPath": "",
    "projectRoot": "",
    "targets": [target_id],
})

doc = {"archiveVersion": "1", "classes": {}, "objectVersion": "77", "objects": objects, "rootObject": project_id}
os.makedirs(PROJ_DIR, exist_ok=True)
with open(os.path.join(PROJ_DIR, "project.pbxproj"), "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2, ensure_ascii=False)

scheme_dir = os.path.join(PROJ_DIR, "xcshareddata", "xcschemes")
os.makedirs(scheme_dir, exist_ok=True)
ref = ('<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{tid}" BuildableName="{n}.app" '
       'BlueprintName="{n}" ReferencedContainer="container:{n}.xcodeproj"/>').format(tid=target_id, n=PRODUCT_NAME)
scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1500" version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
        {ref}
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
    <Testables/>
  </TestAction>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
    <BuildableProductRunnable runnableDebuggingMode="0">
      {ref}
    </BuildableProductRunnable>
  </LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingWorkingDirectory="NO" debugDocumentVersioning="YES">
    <BuildableProductRunnable runnableDebuggingMode="0">
      {ref}
    </BuildableProductRunnable>
  </ProfileAction>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
'''
with open(os.path.join(scheme_dir, PRODUCT_NAME + ".xcscheme"), "w", encoding="utf-8") as f:
    f.write(scheme)
print(f"wrote project.pbxproj: {len(swift_files)} swift, {len(metal_files)} metal, {len(lut_files)} LUT resources")
