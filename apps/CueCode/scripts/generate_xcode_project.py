#!/usr/bin/env python3
"""Generate CodeCues’ dependency-free Xcode project from the source tree.

Run from any directory with Python 3. This does not build the iOS app or invoke
signing. App/Core Swift files, the LTC C source, and the asset catalog are found
at generation time so the command can be rerun after adding source files.
"""

from __future__ import annotations

import hashlib
import json
import plistlib
from pathlib import Path
from xml.etree import ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "CueCode.xcodeproj"


def identifier(key: str) -> str:
    return hashlib.sha256(("CueCode:" + key).encode()).hexdigest()[:24].upper()


def openstep(value: object, level: int = 0) -> str:
    """Serialize the subset of OpenStep property lists used by an Xcode project."""
    pad = "\t" * level
    child_pad = "\t" * (level + 1)
    if isinstance(value, dict):
        lines = ["{"]
        for key, child in value.items():
            lines.append(f"{child_pad}{json.dumps(str(key))} = {openstep(child, level + 1)};")
        lines.append(pad + "}")
        return "\n".join(lines)
    if isinstance(value, (list, tuple)):
        if not value:
            return "()"
        return "(\n" + "\n".join(child_pad + openstep(child, level + 1) + "," for child in value) + "\n" + pad + ")"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    raise TypeError(f"Unsupported property-list value: {type(value).__name__}")


def main() -> None:
    sources = sorted(
        path.relative_to(ROOT).as_posix()
        for folder in (ROOT / "App", ROOT / "Core")
        for path in folder.rglob("*.swift")
    )
    sources.append("CoreC/CueCodeLTC.c")
    support = [
        "App/Info.plist",
        "App/CueCode.entitlements",
        "App/PrivacyInfo.xcprivacy",
        "App/CueCode-Bridging-Header.h",
        "CoreC/include/CueCodeLTC.h",
        "App/Assets.xcassets",
    ]
    for relative in sources + support:
        if not (ROOT / relative).exists():
            raise SystemExit(f"Required project file is missing: {relative}")
    if not any(path.endswith("CueCodeApp.swift") for path in sources):
        raise SystemExit("CueCodeApp.swift was not discovered.")

    with (ROOT / "App/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    forbidden = {
        "UIRequiresFullScreen", "UIBackgroundModes", "NSMicrophoneUsageDescription",
        "NSLocalNetworkUsageDescription", "NSBonjourServices",
    }
    if forbidden.intersection(info):
        raise SystemExit("Info.plist contains permissions or behavior outside this app target's scope.")
    if any(info.get(key) != "CodeCues" for key in ("CFBundleDisplayName", "CFBundleName")):
        raise SystemExit("Expected CodeCues as the app display and bundle name.")

    objects: dict[str, dict[str, object]] = {}

    def add(key: str, isa: str, **fields: object) -> str:
        uid = identifier(key)
        if uid in objects:
            raise SystemExit(f"Duplicate project object: {key}")
        objects[uid] = {"isa": isa, **fields}
        return uid

    file_refs: dict[str, str] = {}
    source_build_files: list[str] = []
    for path in sources + support:
        if path.endswith(".swift"):
            file_type = "sourcecode.swift"
        elif path.endswith(".c"):
            file_type = "sourcecode.c.c"
        elif path.endswith(".h"):
            file_type = "sourcecode.c.h"
        elif path.endswith((".plist", ".xcprivacy", ".entitlements")):
            file_type = "text.plist.xml"
        else:
            file_type = "folder.assetcatalog"
        reference = add(
            "file:" + path, "PBXFileReference", lastKnownFileType=file_type,
            name=Path(path).name, path=path, sourceTree="<group>",
        )
        file_refs[path] = reference
        if path in sources:
            source_build_files.append(add("build:" + path, "PBXBuildFile", fileRef=reference))

    asset_build = add("build:assets", "PBXBuildFile", fileRef=file_refs["App/Assets.xcassets"])
    privacy_build = add("build:privacy", "PBXBuildFile", fileRef=file_refs["App/PrivacyInfo.xcprivacy"])
    product = add(
        "product", "PBXFileReference", explicitFileType="wrapper.application",
        includeInIndex=0, path="CueCode.app", sourceTree="BUILT_PRODUCTS_DIR",
    )
    app_group = add(
        "group:App", "PBXGroup", name="App", sourceTree="<group>",
        children=[uid for path, uid in file_refs.items() if path.startswith("App/")],
    )
    core_group = add(
        "group:Core", "PBXGroup", name="Core", sourceTree="<group>",
        children=[uid for path, uid in file_refs.items() if path.startswith("Core/")],
    )
    c_group = add(
        "group:CoreC", "PBXGroup", name="CoreC", sourceTree="<group>",
        children=[uid for path, uid in file_refs.items() if path.startswith("CoreC/")],
    )
    products_group = add("group:Products", "PBXGroup", name="Products", sourceTree="<group>", children=[product])
    main_group = add("group:root", "PBXGroup", sourceTree="<group>", children=[app_group, core_group, c_group, products_group])
    sources_phase = add(
        "phase:Sources", "PBXSourcesBuildPhase", buildActionMask=2147483647,
        files=source_build_files, runOnlyForDeploymentPostprocessing=0,
    )
    frameworks_phase = add(
        "phase:Frameworks", "PBXFrameworksBuildPhase", buildActionMask=2147483647,
        files=[], runOnlyForDeploymentPostprocessing=0,
    )
    resources_phase = add(
        "phase:Resources", "PBXResourcesBuildPhase", buildActionMask=2147483647,
        files=[asset_build, privacy_build], runOnlyForDeploymentPostprocessing=0,
    )

    project_settings = {
        "ALWAYS_SEARCH_USER_PATHS": "NO",
        "CLANG_ANALYZER_NONNULL": "YES",
        "CLANG_ENABLE_MODULES": "YES",
        "CLANG_ENABLE_OBJC_ARC": "YES",
        "CLANG_WARN_DOCUMENTATION_COMMENTS": "YES",
        "ENABLE_STRICT_OBJC_MSGSEND": "YES",
        "GCC_C_LANGUAGE_STANDARD": "c11",
        "GCC_NO_COMMON_BLOCKS": "YES",
        "GCC_WARN_64_TO_32_BIT_CONVERSION": "YES",
        "IPHONEOS_DEPLOYMENT_TARGET": "17.0",
        "SDKROOT": "iphoneos",
        "SWIFT_VERSION": "5.0",
    }
    target_settings = {
        "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
        "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME": "AccentColor",
        "CODE_SIGN_STYLE": "Automatic",
        "CODE_SIGN_ENTITLEMENTS": "App/CueCode.entitlements",
        "CURRENT_PROJECT_VERSION": "11",
        "DEVELOPMENT_TEAM": "",
        "ENABLE_PREVIEWS": "YES",
        "GENERATE_INFOPLIST_FILE": "NO",
        "HEADER_SEARCH_PATHS": ["$(inherited)", "$(SRCROOT)/CoreC/include"],
        "INFOPLIST_FILE": "App/Info.plist",
        "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"],
        "MARKETING_VERSION": "0.6.0",
        "PRODUCT_BUNDLE_IDENTIFIER": "com.wadelightingtools.CueCode",
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
        "SUPPORTS_MACCATALYST": "NO",
        "SWIFT_EMIT_LOC_STRINGS": "YES",
        "SWIFT_OBJC_BRIDGING_HEADER": "App/CueCode-Bridging-Header.h",
        "TARGETED_DEVICE_FAMILY": "1,2",
    }
    project_configurations = []
    target_configurations = []
    for name in ("Debug", "Release"):
        settings = dict(project_settings)
        if name == "Debug":
            settings.update({
                "DEBUG_INFORMATION_FORMAT": "dwarf", "ENABLE_TESTABILITY": "YES",
                "GCC_OPTIMIZATION_LEVEL": "0", "GCC_PREPROCESSOR_DEFINITIONS": ["DEBUG=1", "$(inherited)"],
                "ONLY_ACTIVE_ARCH": "YES", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": ["DEBUG", "$(inherited)"],
                "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
            })
        else:
            settings.update({
                "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym", "GCC_OPTIMIZATION_LEVEL": "s",
                "ONLY_ACTIVE_ARCH": "NO", "SWIFT_COMPILATION_MODE": "wholemodule",
                "SWIFT_OPTIMIZATION_LEVEL": "-O", "VALIDATE_PRODUCT": "YES",
            })
        project_configurations.append(add("configuration:project:" + name, "XCBuildConfiguration", name=name, buildSettings=settings))
        target_configurations.append(add("configuration:target:" + name, "XCBuildConfiguration", name=name, buildSettings=dict(target_settings)))

    project_configuration_list = add(
        "configurations:project", "XCConfigurationList", buildConfigurations=project_configurations,
        defaultConfigurationIsVisible=0, defaultConfigurationName="Release",
    )
    target_configuration_list = add(
        "configurations:target", "XCConfigurationList", buildConfigurations=target_configurations,
        defaultConfigurationIsVisible=0, defaultConfigurationName="Release",
    )
    target = add(
        "target", "PBXNativeTarget", buildConfigurationList=target_configuration_list,
        buildPhases=[sources_phase, frameworks_phase, resources_phase], buildRules=[], dependencies=[],
        name="CueCode", productName="CueCode", productReference=product,
        productType="com.apple.product-type.application",
    )
    test_sources = sorted((ROOT / "AppleTests").glob("*.swift"))
    test_files = [
        add("file:test:" + path.name, "PBXFileReference", lastKnownFileType="sourcecode.swift",
            path=path.name, sourceTree="<group>") for path in test_sources
    ]
    test_product = add("product:tests", "PBXFileReference", explicitFileType="wrapper.cfbundle",
                       includeInIndex=0, path="CueCodeTests.xctest", sourceTree="BUILT_PRODUCTS_DIR")
    objects[products_group]["children"].append(test_product)
    fixture = add("file:test:reference", "PBXFileReference", lastKnownFileType="file",
                  path="Reference.mp4", sourceTree="<group>")
    objects[main_group]["children"].append(add("group:tests", "PBXGroup", path="AppleTests",
                                               children=[*test_files, fixture], sourceTree="<group>"))
    test_phase = add("phase:tests", "PBXSourcesBuildPhase", buildActionMask=2147483647,
                     files=[add("build:test:" + uid, "PBXBuildFile", fileRef=uid) for uid in test_files],
                     runOnlyForDeploymentPostprocessing=0)
    test_settings = {
        "BUNDLE_LOADER": "$(TEST_HOST)", "TEST_HOST": "$(BUILT_PRODUCTS_DIR)/CueCode.app/CueCode",
        "CODE_SIGN_STYLE": "Automatic", "GENERATE_INFOPLIST_FILE": "YES",
        "PRODUCT_BUNDLE_IDENTIFIER": "com.wadelightingtools.CueCode.tests", "PRODUCT_NAME": "$(TARGET_NAME)",
        "HEADER_SEARCH_PATHS": ["$(inherited)", "$(SRCROOT)/CoreC/include"],
        "SWIFT_OBJC_BRIDGING_HEADER": "App/CueCode-Bridging-Header.h", "TARGETED_DEVICE_FAMILY": "1,2",
    }
    test_configs = [add("configuration:tests:" + name, "XCBuildConfiguration", name=name,
                        buildSettings=test_settings) for name in ("Debug", "Release")]
    test_config_list = add("configurations:tests", "XCConfigurationList", buildConfigurations=test_configs,
                           defaultConfigurationIsVisible=0, defaultConfigurationName="Release")
    proxy = add("proxy:app", "PBXContainerItemProxy", containerPortal=identifier("project"), proxyType=1,
                remoteGlobalIDString=target, remoteInfo="CueCode")
    test_dependency = add("dependency:app", "PBXTargetDependency", target=target, targetProxy=proxy)
    test_resources = add("phase:testResources", "PBXResourcesBuildPhase", buildActionMask=2147483647,
                         files=[add("build:test:reference", "PBXBuildFile", fileRef=fixture)],
                         runOnlyForDeploymentPostprocessing=0)
    test_target = add("target:tests", "PBXNativeTarget", buildConfigurationList=test_config_list,
                      buildPhases=[test_phase, test_resources], buildRules=[], dependencies=[test_dependency],
                      name="CueCodeTests", productName="CueCodeTests", productReference=test_product,
                      productType="com.apple.product-type.bundle.unit-test")
    project = add(
        "project", "PBXProject",
        attributes={
            "BuildIndependentTargetsInParallel": "YES", "LastSwiftUpdateCheck": "2710",
            "LastUpgradeCheck": "2710",
            "TargetAttributes": {target: {"CreatedOnToolsVersion": "27.1", "ProvisioningStyle": "Automatic"}},
        },
        buildConfigurationList=project_configuration_list, compatibilityVersion="Xcode 14.0",
        developmentRegion="en", hasScannedForEncodings=0, knownRegions=["en", "Base"],
        mainGroup=main_group, productRefGroup=products_group, projectDirPath="", projectRoot="", targets=[target, test_target],
    )

    reference_fields = {"fileRef", "buildConfigurationList", "productReference", "mainGroup", "productRefGroup"}
    reference_lists = {"children", "buildConfigurations", "buildPhases", "files", "targets"}
    for uid, item in objects.items():
        for key in reference_fields.intersection(item):
            if item[key] not in objects:
                raise SystemExit(f"Broken project reference {uid}.{key}")
        for key in reference_lists.intersection(item):
            if any(child not in objects for child in item[key]):
                raise SystemExit(f"Broken project reference array {uid}.{key}")

    document = {"archiveVersion": 1, "classes": {}, "objectVersion": 56, "objects": objects, "rootObject": project}
    PROJECT.mkdir(parents=True, exist_ok=True)
    (PROJECT / "project.pbxproj").write_text("// !$*UTF8*$!\n" + openstep(document) + "\n", encoding="utf-8")

    buildable = (
        f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" '
        'BuildableName="CueCode.app" BlueprintName="CueCode" ReferencedContainer="container:CueCode.xcodeproj"/>'
    )
    scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2710" version="1.3">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
        {buildable}
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
    <Testables><TestableReference skipped="NO" parallelizable="NO">
      <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{test_target}" BuildableName="CueCodeTests.xctest" BlueprintName="CueCodeTests" ReferencedContainer="container:CueCode.xcodeproj"/>
    </TestableReference></Testables>
  </TestAction>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
    <BuildableProductRunnable runnableDebuggingMode="0">{buildable}</BuildableProductRunnable>
  </LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
    <BuildableProductRunnable runnableDebuggingMode="0">{buildable}</BuildableProductRunnable>
  </ProfileAction>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
'''
    ET.fromstring(scheme)
    scheme_path = PROJECT / "xcshareddata/xcschemes/CueCode.xcscheme"
    scheme_path.parent.mkdir(parents=True, exist_ok=True)
    scheme_path.write_text(scheme, encoding="utf-8")
    workspace = '<?xml version="1.0" encoding="UTF-8"?>\n<Workspace version="1.0"><FileRef location="self:"/></Workspace>\n'
    ET.fromstring(workspace)
    workspace_path = PROJECT / "project.xcworkspace/contents.xcworkspacedata"
    workspace_path.parent.mkdir(parents=True, exist_ok=True)
    workspace_path.write_text(workspace, encoding="utf-8")
    print(f"Generated {PROJECT.name}: {len(sources)} app sources, {len(test_sources)} iOS test sources, one shared scheme.")
    print("Validated Info.plist, XML documents, source paths, and project-object references.")
    print("Compilation and simulator/device validation still require Xcode on macOS.")


if __name__ == "__main__":
    main()
