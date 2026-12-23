#!/usr/bin/env python3
"""Adds an iOS Simulator slice to App/SideHubJIT/Vendor/idevice.xcframework.

The real idevice library only ships for iPhone. For the Simulator we compile a stand-in from
idevice.h where every function fails with "Not available in the Simulator" (JIT needs a real
iPhone anyway). The device slice is left untouched.
"""
import os, re, subprocess, shutil, plistlib, sys
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fw = os.path.join(root, "App/SideHubJIT/Vendor/idevice.xcframework")
dev = os.path.join(fw, "ios-arm64")
sim = os.path.join(fw, "ios-arm64-simulator")
header = os.path.join(dev, "Headers/idevice.h")
src = re.sub(r'/\*.*?\*/', '', open(header).read(), flags=re.S)
decls = re.findall(r'^([A-Za-z_][\w \*]*?[\s\*])(\w+)\s*\(([^;{]*?)\)\s*;', src, flags=re.M)
out = ['#include <stdlib.h>', '#include <string.h>', '#include "idevice.h"',
       'static IdeviceFfiError *sh_sim_error(void) {',
       '  IdeviceFfiError *e = calloc(1, sizeof(IdeviceFfiError));',
       '  e->code = -1; e->message = strdup("Not available in the Simulator"); return e; }']
for rt, name, args in decls:
    rt = rt.strip()
    if rt.startswith('typedef'):
        continue
    if rt == 'void':
        body = ''
    elif rt == 'struct IdeviceFfiError *':
        body = 'return sh_sim_error();'
    elif rt.endswith('*'):
        body = 'return 0;'
    elif rt.startswith('enum'):
        body = f'return ({rt})1;'
    else:
        body = 'return 0;'
    # idevice_error_free must actually free what we allocate.
    if name == 'idevice_error_free':
        v = re.findall(r'(\w+)\s*$', args.strip())[0]
        body = f'if ({v}) {{ free((void *){v}->message); free({v}); }}'
    out.append(f'{rt} {name}({args.strip()}) {{ {body} }}')
build = os.path.join(root, "build/idevice-sim")
os.makedirs(build, exist_ok=True)
c = os.path.join(build, "idevice_sim_stub.c")
# libplist functions the real static library bundles (called by the Swift code directly).
out += ['#include <stdint.h>',
        'void plist_free(void *p) {}',
        'const char *plist_get_string_ptr(void *p, uint64_t *len) { if (len) *len = 0; return 0; }',
        'void plist_get_uint_val(void *p, uint64_t *v) { if (v) *v = 0; }',
        'void plist_mem_free(void *p) { free(p); }',
        'int plist_to_bin(void *p, char **out, uint32_t *len) { if (out) *out = 0; if (len) *len = 0; return -1; }',
        'int plist_to_xml(void *p, char **out, uint32_t *len) { if (out) *out = 0; if (len) *len = 0; return -1; }']
open(c, "w").write("\n".join(out) + "\n")
sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
objs = []
for arch in ["arm64", "x86_64"]:
    o = os.path.join(build, f"stub-{arch}.o")
    subprocess.check_call(["xcrun", "clang", "-c", c, "-o", o, "-isysroot", sdk, "-target", f"{arch}-apple-ios15.0-simulator",
                           "-I", os.path.join(dev, "Headers"), "-Wno-everything", "-O1"])
    objs.append(o)
shutil.rmtree(sim, ignore_errors=True)
os.makedirs(sim)
fat = []
for arch, o in zip(["arm64", "x86_64"], objs):
    a = os.path.join(build, f"libidevice_ffi-{arch}.a")
    if os.path.exists(a): os.remove(a)
    subprocess.check_call(["xcrun", "libtool", "-static", "-o", a, o])
    fat.append(a)
subprocess.check_call(["xcrun", "lipo", "-create", *fat, "-output", os.path.join(sim, "libidevice_ffi.a")])
shutil.copytree(os.path.join(dev, "Headers"), os.path.join(sim, "Headers"))
info_path = os.path.join(fw, "Info.plist")
info = plistlib.load(open(info_path, "rb"))
libs = [l for l in info["AvailableLibraries"] if l.get("SupportedPlatformVariant") != "simulator"]
libs.append({"LibraryIdentifier": "ios-arm64-simulator", "BinaryPath": "libidevice_ffi.a", "LibraryPath": "libidevice_ffi.a", "HeadersPath": "Headers",
             "SupportedArchitectures": ["arm64", "x86_64"], "SupportedPlatform": "ios", "SupportedPlatformVariant": "simulator"})
info["AvailableLibraries"] = libs
plistlib.dump(info, open(info_path, "wb"))
print(f"Simulator slice: {len(decls)} functions stubbed")
