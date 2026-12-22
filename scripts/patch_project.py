#!/usr/bin/env python3
"""Apply SideHub's changes to the LiveContainer Xcode project (idempotent).

- links the local SideHubJIT package (StikDebug engine) into LiveContainerSwiftUI
- adds a Run Script phase to the LiveContainer app target that copies SideHub resources (JIT scripts)
- raises the iOS deployment target to 17.4 (StikDebug's JIT needs 17.4+)
"""
import re
import sys
from pathlib import Path

proj = Path(sys.argv[1] if len(sys.argv) > 1 else "App/LiveContainer.xcodeproj/project.pbxproj")
app = proj.parent.parent
s = proj.read_text()

if "SideHubJIT" not in s:
    PKG = "5D1E0B0000000000000000A1"
    DEP = "5D1E0B0000000000000000A2"
    BF = "5D1E0B0000000000000000A3"

    # build file
    s = s.replace(
        "/* Begin PBXBuildFile section */\n",
        "/* Begin PBXBuildFile section */\n"
        f"\t\t{BF} /* SideHubJIT in Frameworks */ = {{isa = PBXBuildFile; productRef = {DEP} /* SideHubJIT */; }};\n",
        1,
    )
    # LiveContainerSwiftUI frameworks phase (the one that links SwiftASN1)
    s = s.replace(
        "\t\t\t\t17FCB2D22F1B26B90070E560 /* SwiftASN1 in Frameworks */,\n",
        "\t\t\t\t17FCB2D22F1B26B90070E560 /* SwiftASN1 in Frameworks */,\n"
        f"\t\t\t\t{BF} /* SideHubJIT in Frameworks */,\n",
        1,
    )
    # target's package product dependencies
    s = s.replace(
        "\t\t\t\t17FCB2D12F1B26B90070E560 /* SwiftASN1 */,\n\t\t\t);",
        "\t\t\t\t17FCB2D12F1B26B90070E560 /* SwiftASN1 */,\n"
        f"\t\t\t\t{DEP} /* SideHubJIT */,\n\t\t\t);",
        1,
    )
    # project package references
    s = s.replace(
        "\t\t\t\t17FCB2D02F1B26B90070E560 /* XCRemoteSwiftPackageReference \"swift-asn1\" */,\n",
        "\t\t\t\t17FCB2D02F1B26B90070E560 /* XCRemoteSwiftPackageReference \"swift-asn1\" */,\n"
        f"\t\t\t\t{PKG} /* XCLocalSwiftPackageReference \"SideHubJIT\" */,\n",
        1,
    )
    s = s.replace(
        "/* Begin XCRemoteSwiftPackageReference section */",
        "/* Begin XCLocalSwiftPackageReference section */\n"
        f"\t\t{PKG} /* XCLocalSwiftPackageReference \"SideHubJIT\" */ = {{\n"
        "\t\t\tisa = XCLocalSwiftPackageReference;\n"
        "\t\t\trelativePath = SideHubJIT;\n"
        "\t\t};\n"
        "/* End XCLocalSwiftPackageReference section */\n\n"
        "/* Begin XCRemoteSwiftPackageReference section */",
        1,
    )
    s = s.replace(
        "/* Begin XCSwiftPackageProductDependency section */\n",
        "/* Begin XCSwiftPackageProductDependency section */\n"
        f"\t\t{DEP} /* SideHubJIT */ = {{\n"
        "\t\t\tisa = XCSwiftPackageProductDependency;\n"
        f"\t\t\tpackage = {PKG} /* XCLocalSwiftPackageReference \"SideHubJIT\" */;\n"
        "\t\t\tproductName = SideHubJIT;\n"
        "\t\t};\n",
        1,
    )
    assert s.count("SideHubJIT") >= 8, "package wiring failed"

if "Embed SideHub Resources" not in s:
    PH = "5D1E0B0000000000000000B1"
    # find the LiveContainer application target and append a build phase
    m = re.search(r"(\t\t(\w{24}) /\* LiveContainer \*/ = \{\n\t\t\tisa = PBXNativeTarget;.*?buildPhases = \(\n)(.*?)(\t\t\t\);)", s, re.S)
    assert m, "LiveContainer target not found"
    s = s[: m.end(3)] + f"\t\t\t\t{PH} /* Embed SideHub Resources */,\n" + s[m.end(3):]
    script = (
        f"\t\t{PH} /* Embed SideHub Resources */ = {{\n"
        "\t\t\tisa = PBXShellScriptBuildPhase;\n"
        "\t\t\talwaysOutOfDate = 1;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n\t\t\t);\n"
        "\t\t\tinputPaths = (\n\t\t\t);\n"
        "\t\t\tname = \"Embed SideHub Resources\";\n"
        "\t\t\toutputPaths = (\n\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t\tshellPath = /bin/sh;\n"
        "\t\t\tshellScript = \"\\\"${PROJECT_DIR}/../scripts/embed_resources.sh\\\"\\n\";\n"
        "\t\t};\n"
    )
    s = s.replace("/* Begin PBXShellScriptBuildPhase section */\n",
                  "/* Begin PBXShellScriptBuildPhase section */\n" + script, 1) \
        if "/* Begin PBXShellScriptBuildPhase section */" in s else \
        s.replace("/* Begin PBXSourcesBuildPhase section */",
                  "/* Begin PBXShellScriptBuildPhase section */\n" + script +
                  "/* End PBXShellScriptBuildPhase section */\n\n/* Begin PBXSourcesBuildPhase section */", 1)

s = re.sub(r"IPHONEOS_DEPLOYMENT_TARGET = 1[56]\.\d+;", "IPHONEOS_DEPLOYMENT_TARGET = 17.4;", s)
# user script sandboxing would block the embed script from reading build/ outputs
s = s.replace("ENABLE_USER_SCRIPT_SANDBOXING = YES;", "ENABLE_USER_SCRIPT_SANDBOXING = NO;")

# real signing for Release (upstream ships Release unsigned for IPA builds)
s = s.replace("CODE_SIGNING_REQUIRED = NO;", "CODE_SIGNING_REQUIRED = YES;")
s = s.replace('CODE_SIGN_IDENTITY = "";', 'CODE_SIGN_IDENTITY = "Apple Development";')
s = s.replace("DEVELOPMENT_TEAM = AAAAA11111;", 'DEVELOPMENT_TEAM = "$(DEVELOPMENT_TEAM)";')

# free Apple IDs cannot sign these entitlements
for ent in [app / "entitlements.xml", app / "entitlements.catalyst.xml", app / "LiveProcess" / "LiveProcess.entitlements"]:
    if ent.exists():
        t = ent.read_text()
        t = re.sub(r"\s*<key>com\.apple\.developer\.(kernel\.increased-memory-limit|healthkit[\w.-]*)</key>\s*(<true/>|<array>.*?</array>)", "", t, flags=re.S)
        ent.write_text(t)

proj.write_text(s)
print("patched", proj)
