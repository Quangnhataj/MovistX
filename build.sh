#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_OUT="${APP_OUT:-$HOME/Applications/MovistX.app}"
IINA_FW="/Applications/IINA.app/Contents/Frameworks"

if [ ! -f "$IINA_FW/libmpv.2.dylib" ]; then
  echo "ERROR: Missing $IINA_FW/libmpv.2.dylib" >&2
  exit 1
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Resources"

echo "[1/5] Compiling C GL bridge..."
clang -target arm64-apple-macosx14.0 -O2 -Wall -Wextra -c "$ROOT_DIR/Sources/mpv_gl_helper.c" -o "$BUILD_DIR/mpv_gl_helper.o"

echo "[2/5] Compiling Swift MovistX binary..."
swiftc -target arm64-apple-macosx14.0 -O -swift-version 5 \
  -import-objc-header "$ROOT_DIR/Sources/mpv_bridge.h" \
  "$ROOT_DIR/Sources/MpvEngine.swift" \
  "$ROOT_DIR/Sources/RqbitManager.swift" \
  "$ROOT_DIR/Sources/DebridService.swift" \
  "$ROOT_DIR/Sources/TorrentBridge.swift" \
  "$ROOT_DIR/Sources/CatalogService.swift" \
  "$ROOT_DIR/Sources/MovistCatalogView.swift" \
  "$ROOT_DIR/Sources/SubtitleTranslator.swift" \
  "$ROOT_DIR/Sources/BilingualSubEngine.swift" \
  "$ROOT_DIR/Sources/VideoLayerView.swift" \
  "$ROOT_DIR/Sources/MovistHUD.swift" \
  "$ROOT_DIR/Sources/MainWindowController.swift" \
  "$ROOT_DIR/Sources/AppDelegate.swift" \
  "$BUILD_DIR/mpv_gl_helper.o" \
  -L"$IINA_FW" -lmpv.2 \
  -Xlinker -rpath -Xlinker "$IINA_FW" \
  -framework Cocoa -framework QuartzCore -framework OpenGL -framework CoreFoundation -framework WebKit \
  -o "$APP_OUT/Contents/MacOS/MovistX"

echo "[3/5] Generating AppIcon.icns..."
python3 - <<PY
import os, subprocess, tempfile, zlib, struct

iconset = os.path.join("$BUILD_DIR", "AppIcon.iconset")
os.makedirs(iconset, exist_ok=True)

def make_png(size):
    # Minimal sleek dark rounded-square icon with crisp white play triangle
    w = h = size
    rows = []
    cx = cy = size / 2.0
    r = size * 0.42
    corner = size * 0.20
    # Triangle vertices
    ax, ay = size * 0.39, size * 0.31
    bx, by = size * 0.39, size * 0.69
    px, py = size * 0.70, size * 0.50

    def in_tri(x, y):
        def sign(x1, y1, x2, y2, x3, y3):
            return (x1 - x3) * (y2 - y3) - (x2 - x3) * (y1 - y3)
        d1 = sign(x, y, ax, ay, bx, by)
        d2 = sign(x, y, bx, by, px, py)
        d3 = sign(x, y, px, py, ax, ay)
        has_neg = (d1 < 0) or (d2 < 0) or (d3 < 0)
        has_pos = (d1 > 0) or (d2 > 0) or (d3 > 0)
        return not (has_neg and has_pos)

    for y in range(h):
        row = bytearray([0])
        for x in range(w):
            dx = max(abs(x - cx) - (r - corner), 0.0)
            dy = max(abs(y - cy) - (r - corner), 0.0)
            dist = (dx*dx + dy*dy) ** 0.5
            if dist <= corner:
                if in_tri(x + 0.5, y + 0.5):
                    row.extend((255, 255, 255, 255))
                elif dist > corner - 1.5:
                    row.extend((70, 78, 92, 255))
                else:
                    row.extend((18, 21, 28, 255))
            else:
                row.extend((0, 0, 0, 0))
        rows.append(bytes(row))
    raw = b"".join(rows)
    def chunk(tag, data):
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")

for s, name in [(16,"icon_16x16.png"),(32,"icon_16x16@2x.png"),(32,"icon_32x32.png"),(64,"icon_32x32@2x.png"),
                (128,"icon_128x128.png"),(256,"icon_128x128@2x.png"),(256,"icon_256x256.png"),(512,"icon_256x256@2x.png")]:
    with open(os.path.join(iconset, name), "wb") as f:
        f.write(make_png(s))
subprocess.run(["iconutil", "-c", "icns", iconset, "-o", "$APP_OUT/Contents/Resources/AppIcon.icns"], check=True)
PY

echo "[4/5] Writing Info.plist..."
cat > "$APP_OUT/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>MovistX</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.MovistX</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MovistX</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.5.2</string>
    <key>CFBundleVersion</key>
    <string>18</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>MovistX URL</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>movistx</string>
                <string>magnet</string>
            </array>
        </dict>
    </array>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Video Files</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>mkv</string>
                <string>mp4</string>
                <string>mov</string>
                <string>m4v</string>
                <string>webm</string>
                <string>avi</string>
                <string>ts</string>
                <string>m2ts</string>
                <string>flv</string>
                <string>wmv</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "[5/5] Bundling LT3 + rqbit, signing & creating CLI launcher..."
cp -f "$ROOT_DIR/Sources/lt_stream_daemon.py" "$APP_OUT/Contents/Resources/lt_stream_daemon.py"
chmod +x "$APP_OUT/Contents/Resources/lt_stream_daemon.py"
if [ -x "$ROOT_DIR/Vendor/rqbit-darwin-arm64" ]; then
  cp -f "$ROOT_DIR/Vendor/rqbit-darwin-arm64" "$APP_OUT/Contents/Resources/rqbit"
  chmod +x "$APP_OUT/Contents/Resources/rqbit"
  xattr -cr "$APP_OUT/Contents/Resources/rqbit" 2>/dev/null || true
  codesign --force --sign - "$APP_OUT/Contents/Resources/rqbit" >/dev/null 2>&1 || true
fi
codesign --force --deep --sign - "$APP_OUT"
xattr -dr com.apple.quarantine "$APP_OUT" 2>/dev/null || true
mkdir -p "$HOME/bin"
cat > "$HOME/bin/movistx" <<'CLI'
#!/usr/bin/env bash
set -euo pipefail
if [ "$#" -gt 0 ]; then
  open -a "$HOME/Applications/MovistX.app" --args "$1"
else
  open -a "$HOME/Applications/MovistX.app"
fi
CLI
chmod +x "$HOME/bin/movistx"

echo "BUILD_OK: $APP_OUT"
ls -lh "$APP_OUT/Contents/MacOS/MovistX"
otool -L "$APP_OUT/Contents/MacOS/MovistX" | grep -E "libmpv|MovistX" || true
