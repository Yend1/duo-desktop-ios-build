#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build dist
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
python3 -c 'import json,sys; from pathlib import Path; version=json.loads((Path(sys.argv[1])/"SDKSettings.json").read_text())["Version"]; assert tuple(map(int,version.split("."))) >= (27,1), "Select Xcode with iPhoneOS SDK 27.1 or newer."' "$sdk"
root="$(pwd)"
source_dir="$(mktemp -d "${TMPDIR:-/tmp}/duo-moonlight.XXXXXX")"
trap 'rm -rf "$source_dir"' EXIT
git -C "$source_dir" init -q
git -C "$source_dir" remote add origin https://github.com/moonlight-stream/moonlight-ios.git
git -C "$source_dir" fetch -q --depth 1 origin 02dc9780496eeeac6d01c8bbdccb8b6fe71ef28a
git -C "$source_dir" checkout -q --detach FETCH_HEAD
git -C "$source_dir" submodule update --init --recursive
cp ios/DuoDesktop.m ios/DuoConsole.h ios/DuoConsole.m "$source_dir/Limelight/"
cat > "$source_dir/Limelight/main.m" <<'OBJC'
#define DUO_CONSOLE 1
#import "DuoConsole.m"
#import "DuoDesktop.m"
OBJC
python3 - "$source_dir/Limelight" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
source = root / "Input/StreamView.m"
code = source.read_text()
anchor = "[keyInputField setKeyboardType:UIKeyboardTypeDefault];"
assert code.count(anchor) == 1
source.write_text(code.replace(anchor, anchor + "\n    keyInputField.secureTextEntry = YES;"))
# A previously paired PC must still present the exact stored certificate.
source = root / "Network/HttpManager.m"
code = source.read_text()
before, marker, rest = code.partition("if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust])")
trust, end, after = rest.partition("// Respond to client certificate challenge")
fallback = "completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);"
assert marker and end and trust.count(fallback) == 4
source.write_text(before + marker + trust.replace(fallback, "completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, NULL);") + end + after)
PY
xcodebuild -project "$source_dir/Moonlight.xcodeproj" -scheme Moonlight \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$source_dir/products" CODE_SIGNING_ALLOWED=NO \
  IPHONEOS_DEPLOYMENT_TARGET=16.0 'OTHER_LDFLAGS=$(inherited) -framework WebKit -framework Security' build
app="$source_dir/products/Build/Products/Release-iphoneos/Moonlight.app"
cp "$source_dir/LICENSE.txt" "$app/Moonlight-LICENSE.txt"
python3 "$root/ios/package.py" "$app/Moonlight" dist/DuoDesktop.ipa "$app"

