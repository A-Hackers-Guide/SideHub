#!/usr/bin/env python3
"""Adds the SideHubWidget WidgetKit extension to App/LiveContainer.xcodeproj.

Safe to run more than once (does nothing if the target exists). Uses Xcode 16 synchronized
folders, so any file dropped into App/SideHubWidget or App/SideHubWidgetEngine is built
automatically:
  - App/SideHubWidget        -> widget extension only
  - App/SideHubWidgetEngine  -> widget extension AND the LiveContainerSwiftUI framework (shared engine)
"""
import hashlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PBX = ROOT / "App/LiveContainer.xcodeproj/project.pbxproj"

SHARE_TARGET = "17E23DDE2F443A9300C55733"
SHARE_DEBUG = "17E23DEB2F443A9300C55733"
SHARE_RELEASE = "17E23DEC2F443A9300C55733"
PROJECT_OBJ = "17DCE9952C7067EC00731D42"
APP_TARGET = "17DCE99C2C7067EC00731D42"
SWIFTUI_TARGET = "17413FB42D9C0BAE00F3F928"


def uid(name: str) -> str:
    return hashlib.md5(f"sidehub-widget-{name}".encode()).hexdigest()[:24].upper()


def insert_in_section(text: str, section: str, entry: str) -> str:
    marker = f"/* End {section} section */"
    assert marker in text, section
    return text.replace(marker, entry + marker, 1)


def add_to_list(text: str, owner_id: str, key: str, item: str) -> str:
    """Appends `item` to the `key = ( ... );` list inside the object `owner_id`."""
    m0 = re.search(rf"\n\t\t{owner_id} (/\*[^*]*\*/ )?= \{{", text)
    assert m0, owner_id
    start = m0.start() + 1
    end = text.index("\n\t\t};\n", start)
    block = text[start:end]
    m = re.search(rf"\n(\t+){key} = \(\n", block)
    assert m, (owner_id, key)
    indent = m.group(1) + "\t"
    insert_at = start + m.end()
    return text[:insert_at] + f"{indent}{item},\n" + text[insert_at:]


def main() -> int:
    text = PBX.read_text()
    if "/* SideHubWidget */ = {\n\t\t\tisa = PBXNativeTarget;" in text:
        print("SideHubWidget target already present")
        return 0

    T = uid("target")
    PRODUCT = uid("product")
    GROUP = uid("group")
    ENGINE = uid("engine-group")
    EXC = uid("exceptions")
    SRC, FWK, RES = uid("sources"), uid("frameworks"), uid("resources")
    CFGLIST, DEBUG, RELEASE = uid("cfglist"), uid("debug"), uid("release")
    PROXY, DEP, EMBED = uid("proxy"), uid("dependency"), uid("embed")

    # Build file that embeds the widget in the app, next to ShareExtension.
    text = insert_in_section(text, "PBXBuildFile",
        f"\t\t{EMBED} /* SideHubWidget.appex in Embed Foundation Extensions */ = {{isa = PBXBuildFile; "
        f"fileRef = {PRODUCT} /* SideHubWidget.appex */; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};\n")
    text = insert_in_section(text, "PBXContainerItemProxy",
        f"\t\t{PROXY} /* PBXContainerItemProxy */ = {{\n\t\t\tisa = PBXContainerItemProxy;\n"
        f"\t\t\tcontainerPortal = {PROJECT_OBJ} /* Project object */;\n\t\t\tproxyType = 1;\n"
        f"\t\t\tremoteGlobalIDString = {T};\n\t\t\tremoteInfo = SideHubWidget;\n\t\t}};\n")
    text = insert_in_section(text, "PBXFileReference",
        f"\t\t{PRODUCT} /* SideHubWidget.appex */ = {{isa = PBXFileReference; explicitFileType = \"wrapper.app-extension\"; "
        f"includeInIndex = 0; path = SideHubWidget.appex; sourceTree = BUILT_PRODUCTS_DIR; }};\n")
    text = insert_in_section(text, "PBXFileSystemSynchronizedBuildFileExceptionSet",
        f"\t\t{EXC} /* PBXFileSystemSynchronizedBuildFileExceptionSet */ = {{\n"
        f"\t\t\tisa = PBXFileSystemSynchronizedBuildFileExceptionSet;\n\t\t\tmembershipExceptions = (\n"
        f"\t\t\t\tInfo.plist,\n\t\t\t);\n\t\t\ttarget = {T} /* SideHubWidget */;\n\t\t}};\n")
    text = insert_in_section(text, "PBXFileSystemSynchronizedRootGroup",
        f"\t\t{GROUP} /* SideHubWidget */ = {{isa = PBXFileSystemSynchronizedRootGroup; exceptions = ({EXC} "
        f"/* PBXFileSystemSynchronizedBuildFileExceptionSet */, ); explicitFileTypes = {{}}; explicitFolders = (); "
        f"path = SideHubWidget; sourceTree = \"<group>\"; }};\n"
        f"\t\t{ENGINE} /* SideHubWidgetEngine */ = {{isa = PBXFileSystemSynchronizedRootGroup; explicitFileTypes = {{}}; "
        f"explicitFolders = (); path = SideHubWidgetEngine; sourceTree = \"<group>\"; }};\n")
    for phase_id, isa, name in [(SRC, "PBXSourcesBuildPhase", "Sources"),
                                (FWK, "PBXFrameworksBuildPhase", "Frameworks"),
                                (RES, "PBXResourcesBuildPhase", "Resources")]:
        text = insert_in_section(text, isa,
            f"\t\t{phase_id} /* {name} */ = {{\n\t\t\tisa = {isa};\n\t\t\tbuildActionMask = 2147483647;\n"
            f"\t\t\tfiles = (\n\t\t\t);\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t}};\n")
    text = insert_in_section(text, "PBXNativeTarget",
        f"\t\t{T} /* SideHubWidget */ = {{\n\t\t\tisa = PBXNativeTarget;\n"
        f"\t\t\tbuildConfigurationList = {CFGLIST} /* Build configuration list for PBXNativeTarget \"SideHubWidget\" */;\n"
        f"\t\t\tbuildPhases = (\n\t\t\t\t{SRC} /* Sources */,\n\t\t\t\t{FWK} /* Frameworks */,\n\t\t\t\t{RES} /* Resources */,\n\t\t\t);\n"
        f"\t\t\tbuildRules = (\n\t\t\t);\n\t\t\tdependencies = (\n\t\t\t);\n"
        f"\t\t\tfileSystemSynchronizedGroups = (\n\t\t\t\t{GROUP} /* SideHubWidget */,\n\t\t\t\t{ENGINE} /* SideHubWidgetEngine */,\n\t\t\t);\n"
        f"\t\t\tname = SideHubWidget;\n\t\t\tpackageProductDependencies = (\n\t\t\t);\n\t\t\tproductName = SideHubWidget;\n"
        f"\t\t\tproductReference = {PRODUCT} /* SideHubWidget.appex */;\n"
        f"\t\t\tproductType = \"com.apple.product-type.app-extension\";\n\t\t}};\n")
    text = insert_in_section(text, "PBXTargetDependency",
        f"\t\t{DEP} /* PBXTargetDependency */ = {{\n\t\t\tisa = PBXTargetDependency;\n"
        f"\t\t\ttarget = {T} /* SideHubWidget */;\n\t\t\ttargetProxy = {PROXY} /* PBXContainerItemProxy */;\n\t\t}};\n")

    # Build configurations: copy ShareExtension's, then adjust.
    def clone_config(src_id: str, new_id: str) -> str:
        start = text.index(f"\t\t{src_id} /* ")
        end = text.index("\n\t\t};\n", start) + len("\n\t\t};\n")
        block = text[start:end].replace(src_id, new_id, 1)
        block = block.replace("ShareExtension.xcconfig", "SideHubWidget.xcconfig")
        block = block.replace("ShareExtension/ShareExtension.entitlements", "SideHubWidget/SideHubWidget.entitlements")
        block = block.replace("ShareExtension/Info.plist", "SideHubWidget/Info.plist")
        block = block.replace("INFOPLIST_KEY_CFBundleDisplayName = ShareExtension;", "INFOPLIST_KEY_CFBundleDisplayName = SideHub;")
        block = re.sub(r"\t+SWIFT_OBJC_BRIDGING_HEADER = [^;]+;\n", "", block)
        return block
    configs = clone_config(SHARE_DEBUG, DEBUG) + clone_config(SHARE_RELEASE, RELEASE)
    text = insert_in_section(text, "XCBuildConfiguration", configs)
    text = insert_in_section(text, "XCConfigurationList",
        f"\t\t{CFGLIST} /* Build configuration list for PBXNativeTarget \"SideHubWidget\" */ = {{\n"
        f"\t\t\tisa = XCConfigurationList;\n\t\t\tbuildConfigurations = (\n\t\t\t\t{DEBUG} /* Debug */,\n"
        f"\t\t\t\t{RELEASE} /* Release */,\n\t\t\t);\n\t\t\tdefaultConfigurationIsVisible = 0;\n"
        f"\t\t\tdefaultConfigurationName = Release;\n\t\t}};\n")

    # Wire it into the app: dependency, embed phase, project target list, groups.
    text = add_to_list(text, APP_TARGET, "dependencies", f"{DEP} /* PBXTargetDependency */")
    embed_phase = re.search(r"\t\t(\w{24}) /\* Embed Foundation Extensions \*/ = \{", text).group(1)
    text = add_to_list(text, embed_phase, "files", f"{EMBED} /* SideHubWidget.appex in Embed Foundation Extensions */")
    text = add_to_list(text, PROJECT_OBJ, "targets", f"{T} /* SideHubWidget */")
    text = add_to_list(text, SWIFTUI_TARGET, "fileSystemSynchronizedGroups", f"{ENGINE} /* SideHubWidgetEngine */")
    main_group = re.search(r"mainGroup = (\w{24})", text).group(1)
    text = add_to_list(text, main_group, "children", f"{GROUP} /* SideHubWidget */")
    text = add_to_list(text, main_group, "children", f"{ENGINE} /* SideHubWidgetEngine */")
    products = re.search(r"productRefGroup = (\w{24})", text).group(1)
    text = add_to_list(text, products, "children", f"{PRODUCT} /* SideHubWidget.appex */")

    PBX.write_text(text)
    print("Added SideHubWidget target")
    return 0


if __name__ == "__main__":
    sys.exit(main())
