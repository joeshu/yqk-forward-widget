#!/bin/bash
# Exercises the real embedded libmpv and Metal surface in an iOS simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=mpv-preview
APP="$OUT/CCTVMPVSmoke.app"
mkdir -p "$APP"
python3 Scripts/prepare_mpv_runtime.py "$APP" --simulator
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator clang -target arm64-apple-ios17.0-simulator -isysroot "$SDK" -fobjc-arc \
  -I Sources -I Sources/Include -DCCTV_MPV_SMOKE=1 \
  Tests/MPVSmoke/main.m Sources/MediaPlaybackMPVAdapter.m Sources/HostMPVLifecycle.c Sources/MediaPlaybackFullscreenHost.m \
  Sources/HostTheme.m Sources/HostThemePalette.m Sources/HostLiquidGlass.m Sources/HostDesignSystem.m Sources/PlaybackOverlayController.m \
  -framework Foundation -framework UIKit -framework QuartzCore -framework CoreMedia -framework CoreGraphics \
  -framework CoreVideo -framework MediaPlayer -framework AVFoundation -framework AVKit \
  -o "$APP/CCTVMPVSmoke" 2>&1 | tee "$OUT/compile.log"
python3 - "$APP" <<'PY'
import pathlib, plistlib, sys
app = pathlib.Path(sys.argv[1])
info = dict(CFBundleIdentifier='com.example.cctvhost.mpvsmoke', CFBundleExecutable='CCTVMPVSmoke',
            CFBundleName='CCTV MPV Smoke', CFBundlePackageType='APPL', CFBundleVersion='1',
            CFBundleShortVersionString='1.0', MinimumOSVersion='17.0', UIDeviceFamily=[1,2],
            UILaunchScreen={}, UISupportedInterfaceOrientations=['UIInterfaceOrientationPortrait',
                'UIInterfaceOrientationLandscapeLeft','UIInterfaceOrientationLandscapeRight'])
(app / 'Info.plist').write_bytes(plistlib.dumps(info))
PY
cp Tests/MPVSmoke/video_fixture.mp4 "$APP/fixture.mp4"
codesign --force --sign - "$APP/Frameworks/CCTVMPVCore.framework"
codesign --force --sign - "$APP"
SIM=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=json.load(sys.stdin); devices=[v for k,vs in d["devices"].items() if "iOS" in k for v in vs if v["name"].startswith("iPhone")]; selected=next((v for v in devices if v["name"]=="iPhone 17"),None) or (devices[0] if devices else None); selected is None and sys.exit("No iPhone simulator available"); (selected["name"]!="iPhone 17") and print("WARNING: iPhone 17 simulator not available, using \""+selected["name"]+"\" instead", file=sys.stderr); print(selected["udid"])')
xcrun simctl boot "$SIM" || true
xcrun simctl bootstatus "$SIM" -b
xcrun simctl uninstall "$SIM" com.example.cctvhost.mpvsmoke || true
xcrun simctl install "$SIM" "$APP"
DENIED_PORT_FILE=$(mktemp)
python3 - "$DENIED_PORT_FILE" <<'PY' &
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys

class DeniedHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_error(403)

with ThreadingHTTPServer(("127.0.0.1", 0), DeniedHandler) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
PY
DENIED_SERVER_PID=$!
trap 'kill "$DENIED_SERVER_PID" 2>/dev/null || true; rm -f "$DENIED_PORT_FILE"' EXIT
for attempt in $(seq 1 50); do [ -s "$DENIED_PORT_FILE" ] && break; sleep 0.1; done
[ -s "$DENIED_PORT_FILE" ]
xcrun simctl launch "$SIM" com.example.cctvhost.mpvsmoke -denyPort "$(cat "$DENIED_PORT_FILE")"
CONTAINER=$(xcrun simctl get_app_container "$SIM" com.example.cctvhost.mpvsmoke data)
RESULT="$CONTAINER/Documents/mpv-results.json"
for attempt in $(seq 1 600); do
  if [ -f "$CONTAINER/Documents/mpv-frame-ready" ]; then
    xcrun simctl io "$SIM" screenshot "$OUT/fullscreen.png"
    touch "$CONTAINER/Documents/mpv-frame-captured"
    break
  fi
  [ -f "$RESULT" ] && break
  sleep 0.2
done
for attempt in $(seq 1 180); do [ -f "$RESULT" ] && break; sleep 1; done
xcrun simctl spawn "$SIM" log show --last 5m --style compact --predicate 'process == "CCTVMPVSmoke"' > "$OUT/simulator.log" 2>&1 || true
if [ ! -f "$RESULT" ]; then echo '::error::MPV simulator smoke did not complete'; exit 1; fi
cp "$RESULT" "$OUT/results.json"
python3 - "$OUT/results.json" <<'PY'
import json,sys
result=json.load(open(sys.argv[1])); print(json.dumps(result,ensure_ascii=False,indent=2))
assert result['passed'] and result['rounds']==3,result
PY
swift Tests/MPVSmoke/validate-screenshot.swift "$OUT/fullscreen.png" | tee "$OUT/screenshot-check.log"
xcrun simctl terminate "$SIM" com.example.cctvhost.mpvsmoke || true
