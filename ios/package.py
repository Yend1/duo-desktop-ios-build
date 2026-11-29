"""Package a linked arm64 iOS device executable for personal signing."""

import plistlib, sys, zipfile, stat, struct
from pathlib import Path
from PIL import Image, ImageDraw
import io

app = "DuoDesktop"
orient = [
    "UIInterfaceOrientationPortrait",
    "UIInterfaceOrientationPortraitUpsideDown",
    "UIInterfaceOrientationLandscapeLeft",
    "UIInterfaceOrientationLandscapeRight",
]
info = dict(
    CFBundleIdentifier="com.personal.duo.desktop",
    CFBundleName=app,
    CFBundleDisplayName="Duo Desktop",
    CFBundleExecutable=app,
    CFBundleInfoDictionaryVersion="6.0",
    CFBundlePackageType="APPL",
    CFBundleShortVersionString="0.2.4",
    CFBundleVersion="6",
    MinimumOSVersion="16.0",
    CFBundleSupportedPlatforms=["iPhoneOS"],
    UIDeviceFamily=[1, 2],
    LSRequiresIPhoneOS=True,
    UIRequiredDeviceCapabilities=["arm64"],
    UILaunchScreen={},
    UISupportedInterfaceOrientations=orient,
    CFBundleURLTypes=[
        dict(CFBundleURLName="Duo Desktop pairing", CFBundleURLSchemes=["duodesk"])
    ],
    NSLocalNetworkUsageDescription="Connect to your paired Windows PC and stream your desktop.",
    UIApplicationSceneManifest=dict(
        UIApplicationSupportsMultipleScenes=False,
        UISceneConfigurations={
            "UIWindowSceneSessionRoleApplication": [
                dict(
                    UISceneConfigurationName="Desktop",
                    UISceneDelegateClassName="DeskScene",
                )
            ]
        },
    ),
    CFBundleIcons=dict(CFBundlePrimaryIcon=dict(CFBundleIconFiles=["Icon60"])),
)
info["UISupportedInterfaceOrientations~ipad"] = orient
info["NSAppTransportSecurity"] = {"NSAllowsLocalNetworking": True}
info["CFBundleIcons~ipad"] = dict(
    CFBundlePrimaryIcon=dict(CFBundleIconFiles=["Icon76"])
)


def write(z, name, data, mode=0o644):
    item = zipfile.ZipInfo("Payload/DuoDesktop.app/" + name)
    item.create_system = 3
    item.external_attr = (stat.S_IFREG | mode) << 16
    item.compress_type = zipfile.ZIP_DEFLATED
    z.writestr(item, data)


exe = Path(sys.argv[1]).read_bytes()
resources = Path(sys.argv[3]) if len(sys.argv) > 3 else None
if resources:
    if not list(resources.glob("*.momd")):
        raise SystemExit("Missing the embedded viewer's compiled Core Data model")
    info.update(CFBundleShortVersionString="0.3.0", CFBundleVersion="7")
    info["NSBluetoothAlwaysUsageDescription"] = "Support a connected Bluetooth mouse in the Windows viewer."
if exe[:4] != b"\xcf\xfa\xed\xfe":
    raise SystemExit("Expected a 64-bit Mach-O executable")
offset = 32
for _ in range(struct.unpack_from("<I", exe, 16)[0]):
    command, size = struct.unpack_from("<II", exe, offset)
    if command == 0x32:  # LC_BUILD_VERSION
        platform, _, sdk = struct.unpack_from("<III", exe, offset + 8)
        if platform != 2 or sdk < 0x1B0100:
            raise SystemExit("Expected an arm64 iPhoneOS build linked with SDK 27.1 or newer")
        version = f"{sdk >> 16}.{(sdk >> 8) & 255}"
        info.update(DTPlatformName="iphoneos", DTSDKName="iphoneos" + version, DTPlatformVersion=version)
        break
    offset += size
else:
    raise SystemExit("Missing device SDK version in executable")
with zipfile.ZipFile(sys.argv[2], "w") as z:
    if resources:
        binary = Path(sys.argv[1]).resolve()
        for path in sorted(resources.rglob("*")):
            rel = path.relative_to(resources)
            if (not path.is_file() or path.resolve() == binary or
                    rel.as_posix() in ("Info.plist", "embedded.mobileprovision", "PkgInfo") or
                    "_CodeSignature" in rel.parts):
                continue
            write(z, rel.as_posix(), path.read_bytes(), path.stat().st_mode & 0o777)
    write(z, app, exe, 0o755)
    write(z, "Info.plist", plistlib.dumps(info))
    for filename, n in [
        ("Icon60@2x.png", 120),
        ("Icon60@3x.png", 180),
        ("Icon76@2x.png", 152),
    ]:
        img = Image.new("RGB", (512, 512), "#13282d")
        g = ImageDraw.Draw(img)
        g.rounded_rectangle((64, 90, 448, 370), radius=28, outline="#b1efe2", width=21)
        g.line((154, 418, 357, 418), fill="#b1efe2", width=21)
        g.line((255, 365, 255, 418), fill="#b1efe2", width=21)
        g.polygon([(190, 158), (325, 257), (259, 267), (231, 321)], fill="#f7f5e7")
        buf = io.BytesIO()
        img.resize((n, n), Image.Resampling.LANCZOS).save(buf, "PNG")
        write(z, filename, buf.getvalue())
