#!/bin/bash
# 直接调用 clang 构建 .app（不依赖 XcodeGen），用于 CI 与本地无工程文件场景
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${PY_DISABLE:-}" ] && { [ ! -s GeneratedJS/yangshipin.bundle.js ] || [ ! -s GeneratedJS/js-runtime.bundle.js ] || [ ! -s GeneratedJS/node-fetch.bundle.cjs ]; }; then
  npm ci --prefix JSPlugins --no-audit --no-fund
  npm run build --prefix JSPlugins
  npm test --prefix JSPlugins
fi
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK: $SDK"
xcrun --sdk iphoneos clang --version | head -2

OUT="${CCTV_OUT:-build}"
APP="$OUT/CCTVHost.app"
rm -rf "$OUT"
mkdir -p "$APP"
cp Resources/Info.plist "$APP/Info.plist"
cp Resources/*.json "$APP/" 2>/dev/null || true
cp -R Resources/BuiltinMedia "$APP/BuiltinMedia"
# GitHub Actions assigns a monotonically increasing workflow run number. Keep
# local builds reproducible with the plist fallback, but stamp CI IPAs uniquely.
if [[ "${GITHUB_RUN_NUMBER:-}" =~ ^[0-9]+$ ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${GITHUB_RUN_NUMBER}" "$APP/Info.plist"
fi
# Marketing version starts at 1.1 and increments by one per build. The workflow
# computes the next version from the latest release and passes it in
# CCTV_NEXT_VERSION; local builds keep the plist fallback (1.1). The baseline
# variant below still forces 0.9.0 when CCTV_BASELINE is set.
if [[ -n "${CCTV_NEXT_VERSION:-}" && "${CCTV_NEXT_VERSION}" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${CCTV_NEXT_VERSION}" "$APP/Info.plist"
fi
if [ -n "${PY_DISABLE:-}" ]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.example.cctvhost.nopy' "$APP/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName CCTVHost 无PY' "$APP/Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :CCTVHostBuildVariant string no-python' "$APP/Info.plist"
else
  /usr/libexec/PlistBuddy -c 'Add :CCTVHostBuildVariant string full' "$APP/Info.plist"
fi
if [ -n "${CCTV_BASELINE:-}" ]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.example.cctvhost.baseline09.nopy' "$APP/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName CCTVHost 0.9对照' "$APP/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 0.9.0' "$APP/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CCTVHostBuildVariant baseline09' "$APP/Info.plist"
fi
ICON_PARTIAL="$OUT/assetcatalog-info.plist"
xcrun --sdk iphoneos actool --output-format human-readable-text --notices --warnings \
  --platform iphoneos --minimum-deployment-target 26.0 --target-device iphone --target-device ipad \
  --app-icon AppIcon --compress-pngs --compile "$APP" \
  --output-partial-info-plist "$ICON_PARTIAL" Resources/Assets.xcassets
python3 - "$APP/Info.plist" "$ICON_PARTIAL" <<'PY'
import plistlib,sys
base_path,icon_path=sys.argv[1:]
with open(base_path,'rb') as f: base=plistlib.load(f)
with open(icon_path,'rb') as f: icon=plistlib.load(f)
base.update(icon)
with open(base_path,'wb') as f: plistlib.dump(base,f,sort_keys=False)
assert 'CFBundleIcons' in base and 'CFBundlePrimaryIcon' in base['CFBundleIcons']
PY
[ -s "$APP/Assets.car" ] || { echo "::error::AppIcon asset catalog did not produce Assets.car"; exit 1; }
if [ -z "${PY_DISABLE:-}" ]; then cp Plugins/ysp-live.py "$APP/ysp-live.py"; cp Scripts/host_service_runtime.py "$APP/host_service_runtime.py"; cp Plugins/yangshipin-js.py "$APP/yangshipin-js.py"; cp GeneratedJS/* "$APP/"; mkdir -p "$APP/JSPlugins"; cp -R JSPlugins/yangshipin JSPlugins/compat "$APP/JSPlugins/"; fi
if [ -z "${PY_DISABLE:-}" ]; then
  cp Plugins/media-service.py Plugins/host_media_runtime.py Plugins/host_media_capabilities.py Plugins/media-capabilities.json Plugins/host_media_servers.py Plugins/host_smb2.py Plugins/host_media_relay.py Plugins/host_media_url.py Plugins/host_dash.py Plugins/csp_adapter.py Plugins/example-encrypted-media.py Plugins/node-plugin-host.cjs "$APP/"
  cp -R Plugins/base "$APP/base"
  cp -R Plugins/lxml "$APP/lxml"
  cp Plugins/pyquery.py "$APP/pyquery.py"
  cp Resources/NodeMobile-LICENSE.txt "$APP/"
  python3 Scripts/prepare_node_runtime.py "$APP"
  if [ "${CCTV_MPV_DISABLE:-}" != "1" ]; then python3 Scripts/prepare_mpv_runtime.py "$APP"; fi
fi
printf 'APPL????' > "$APP/PkgInfo"
mkdir -p "$APP/Frameworks"

# --- 内置 CPython（Python-Apple-support device slice） ---
PY_VER=3.13
PY_TGZ=/tmp/python-ios.tar.gz
if [ -z "${PY_DISABLE:-}" ]; then
  if [ ! -s "$PY_TGZ" ]; then
    curl --fail --location --silent --show-error -o "$PY_TGZ" "https://github.com/beeware/Python-Apple-support/releases/download/3.13-b16/Python-${PY_VER}-iOS-support.b16.tar.gz"
  fi
  rm -rf /tmp/pyroot && mkdir -p /tmp/pyroot
  tar -xzf "$PY_TGZ" -C /tmp/pyroot
  PY_ROOT=/tmp/pyroot/Python.xcframework
  PY_INC="$PY_ROOT/ios-arm64/include/python3.13"
  PY_LIB="$PY_ROOT/ios-arm64/Python.framework"
  DEVICE_LIB="$PY_ROOT/ios-arm64/lib-arm64/python3.13"
  STDLIB="$PY_ROOT/lib/python3.13"
  DYNLOAD="$DEVICE_LIB/lib-dynload"
  for required in "$PY_INC/Python.h" "$PY_LIB/Python" "$STDLIB" "$DYNLOAD"; do
    if [ ! -e "$required" ]; then echo "::error::Required iOS CPython runtime item missing: $required"; exit 1; fi
  done
  for module in _ssl _socket _hashlib select _struct; do
    if ! compgen -G "$DYNLOAD/${module}.*.so" >/dev/null; then echo "::error::Missing iOS device Python extension: $module"; exit 1; fi
  done
  mkdir -p "$APP/python/lib/python${PY_VER}" "$APP/python/ssl"
  cp -R "$STDLIB/" "$APP/python/lib/python${PY_VER}/"
  cp -R "$DEVICE_LIB/" "$APP/python/lib/python${PY_VER}/"
  python3 -m pip install --disable-pip-version-check --no-compile --only-binary=:all: --platform any --implementation py --python-version 3.13 \
    --target "$APP/python/lib/python${PY_VER}/site-packages" -r Scripts/media-python-requirements.txt
  cp -R Plugins/crypto_compat/Crypto "$APP/python/lib/python${PY_VER}/site-packages/Crypto"
  cp -R Plugins/crypto_compat/Cryptodome "$APP/python/lib/python${PY_VER}/site-packages/Cryptodome"
  cp Plugins/hostcrypto.py "$APP/python/lib/python${PY_VER}/site-packages/hostcrypto.py"
  cp Plugins/cctvhost_ffmpeg.py "$APP/python/lib/python${PY_VER}/site-packages/cctvhost_ffmpeg.py"
  rm -rf "$APP/python/lib/python${PY_VER}/test" "$APP/python/lib/python${PY_VER}/idlelib" \
         "$APP/python/lib/python${PY_VER}/tkinter" "$APP/python/lib/python${PY_VER}/ensurepip" \
         "$APP/python/lib/python${PY_VER}/turtledemo" "$APP/python/lib/python${PY_VER}/distutils" \
         "$APP/python/lib/python${PY_VER}/pydoc_data" "$APP/python/lib/python${PY_VER}/lib2to3" \
         "$APP/python/lib/python${PY_VER}/unittest" "$APP/python/lib/python${PY_VER}/_pyrepl" \
         "$APP/python/lib/python${PY_VER}/xmlrpc" "$APP/python/lib/python${PY_VER}/wsgiref" \
         "$APP/python/lib/python${PY_VER}/venv" "$APP/python/lib/python${PY_VER}/curses" \
         "$APP/python/lib/python${PY_VER}/dbm" "$APP/python/lib/python${PY_VER}/doctest.py" \
         "$APP/python/lib/python${PY_VER}/pdb.py" "$APP/python/lib/python${PY_VER}/turtle.py" \
         "$APP/python/lib/python${PY_VER}/antigravity.py" "$APP/python/lib/python${PY_VER}/this.py" \
         "$APP/python/lib/python${PY_VER}"/config-* "$APP/python/lib/python${PY_VER}/site-packages"/*.dist-info
  find "$APP/python/lib/python${PY_VER}" -type d -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true
  find "$APP/python/lib/python${PY_VER}" -name '*.pyc' -delete
  HOST_PY_VER="$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  if [ "$HOST_PY_VER" = "$PY_VER" ]; then
    PYTHONHASHSEED=0 python3 -m compileall -q -f --invalidation-mode unchecked-hash "$APP/python/lib/python${PY_VER}" || true
  fi
  rm -f "$APP/python/lib/python${PY_VER}/lib-dynload"/_test*.so \
        "$APP/python/lib/python${PY_VER}/lib-dynload"/xxlimited*.so \
        "$APP/python/lib/python${PY_VER}/lib-dynload"/xxsubtype*.so \
        "$APP/python/lib/python${PY_VER}/lib-dynload"/_ctypes_test*.so
  for extension in "$APP/python/lib/python${PY_VER}/lib-dynload"/*.so; do
    [ -f "$extension" ] || continue
    filename=$(basename "$extension"); module=${filename%%.*}; framework="$APP/Frameworks/${module}.framework"
    mkdir -p "$framework"
    cp "$extension" "$framework/$module"
    cat > "$framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>$module</string><key>CFBundleIdentifier</key><string>org.python.extension.$module</string><key>CFBundlePackageType</key><string>FMWK</string></dict></plist>
PLIST
    printf 'Frameworks/%s.framework/%s\n' "$module" "$module" > "${extension%.so}.fwork"
    rm "$extension"
  done
  if [ ! -s /etc/ssl/cert.pem ]; then echo "::error::macOS CA bundle /etc/ssl/cert.pem missing; refusing to package TLS runtime"; exit 1; fi
  cp /etc/ssl/cert.pem "$APP/python/ssl/cert.pem"
  python3 Scripts/python_bootstrap.py --validate "$APP/python" --version "$PY_VER"
  cp -R "$PY_LIB" "$APP/Frameworks/"
else
  echo "::warning::PY_DISABLE requested; producing runtime-disabled build (plugin start reports error)"
fi
for f in Frameworks/*.framework; do
  cp -R "$f" "$APP/Frameworks/"
done

SOURCES=$(find Sources -maxdepth 1 \( -name '*.m' -o -name '*.c' \) -print | sort | tr '\n' ' ')

# The release app always embeds the real JAR runtime. A missing runtime fails the build.
JAR_ROOT="${CCTV_JAR_CACHE:-$PWD/.jar-runtime}/iphoneos"
if [ ! -s "$JAR_ROOT/lib/libTVAppleRuntime.a" ]; then bash Scripts/prepare_jar_runtime.sh ios; fi
cp -R "$JAR_ROOT/Resources/" "$APP/"
# Store JavaHost JARs uncompressed so outer zip -9 compresses across class files (same strategy as jlink --compress=zip-0).
python3 - "$APP/JavaHost" <<'PY'
import pathlib, sys, zipfile
root = pathlib.Path(sys.argv[1])
if root.is_dir():
    for jar in sorted(root.rglob("*.jar")):
        tmp = jar.with_suffix(".jar.tmp")
        with zipfile.ZipFile(jar, "r") as zin, zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_STORED) as zout:
            for info in zin.infolist():
                zout.writestr(info, zin.read(info.filename), compress_type=zipfile.ZIP_STORED)
        tmp.replace(jar)
PY
JAR_FLAGS=(-DCCTV_JAR_ENABLED=1 -I "$JAR_ROOT/include" "$JAR_ROOT/AppleRuntime.m" -Wl,-force_load,"$JAR_ROOT/lib/libTVAppleRuntime.a" -Wl,-export_dynamic)
/usr/libexec/PlistBuddy -c 'Set :MinimumOSVersion 26.0' "$APP/Info.plist" 2>/dev/null || \
  /usr/libexec/PlistBuddy -c 'Add :MinimumOSVersion string 26.0' "$APP/Info.plist"

set -x
clang -arch arm64 \
  -isysroot "$SDK" \
  -miphoneos-version-min=26.0 \
  -fobjc-arc -Oz -g \
  -I Sources/Include \
  -F Frameworks \
  -framework WebKit -framework JavaScriptCore -framework Security -framework Foundation -framework UIKit -framework ImageIO -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework UniformTypeIdentifiers -framework QuartzCore -framework MetricKit \
  -framework CNPlayerSDK -framework CicadaPlayerSDK -framework alivcffmpeg -framework AVFoundation -framework MediaPlayer -framework AVKit -framework UserNotifications -framework Metal -framework Network \
  $( [ -z "${PY_DISABLE:-}" ] && echo "-F $APP/Frameworks -framework Python -I $PY_INC" ) \
  -lz -lsqlite3 -lbz2 -liconv -lc++ \
  -Wl,-rpath,@executable_path/Frameworks \
  -Wl,-undefined,dynamic_lookup \
  -ObjC -lresolv \
  $SOURCES "${JAR_FLAGS[@]}" \
  -o "$APP/CCTVHost"
set +x

xcrun dsymutil "$APP/CCTVHost" -o "$OUT/CCTVHost.app.dSYM"
rm -rf "$APP/CCTVHost.dSYM"
xcrun strip -x "$APP/CCTVHost" 2>/dev/null || true
for fw_bin in "$APP/Frameworks"/*.framework/*; do
  if [ -f "$fw_bin" ] && [[ "$(basename "$fw_bin")" != *.plist ]] && [[ "$(basename "$fw_bin")" != *.json ]] && [[ "$(basename "$fw_bin")" != *.md ]]; then
    xcrun strip -x "$fw_bin" 2>/dev/null || true
  fi
done

file "$APP/CCTVHost"
otool -L "$APP/CCTVHost" | head -12

mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
cd "$OUT"
zip -9 -qry CCTVHost-unsigned.ipa Payload
unzip -l CCTVHost-unsigned.ipa | head -12
shasum -a 256 CCTVHost-unsigned.ipa | tee CCTVHost-unsigned.ipa.sha256
