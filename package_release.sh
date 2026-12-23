#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="1.5.2"
BUILD_NUM="18"
BUILD_DIR="$ROOT_DIR/build_dist"
DIST_DIR="$ROOT_DIR/dist"
APP_OUT="$DIST_DIR/MovistX.app"
FW_OUT="$APP_OUT/Contents/Frameworks"
IINA_FW="/Applications/IINA.app/Contents/Frameworks"
DMG_STAGE="$BUILD_DIR/dmg_stage"
DMG_OUT="$DIST_DIR/MovistX-v${VERSION}-AppleSilicon.dmg"
ZIP_OUT="$DIST_DIR/MovistX-v${VERSION}-AppleSilicon.zip"

if [ ! -f "$IINA_FW/libmpv.2.dylib" ]; then
  echo "ERROR: Missing $IINA_FW/libmpv.2.dylib (cần cài IINA trên máy build để trích libmpv arm64)" >&2
  exit 1
fi

pkill -x MovistX 2>/dev/null || true
rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$BUILD_DIR" "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Resources" "$FW_OUT" "$DMG_STAGE"

echo "[1/7] Compiling C GL bridge (arm64)..."
clang -target arm64-apple-macosx14.0 -O2 -Wall -Wextra \
  -c "$ROOT_DIR/Sources/mpv_gl_helper.c" -o "$BUILD_DIR/mpv_gl_helper.o"

echo "[2/7] Compiling standalone Swift MovistX binary (arm64)..."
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
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -framework Cocoa -framework QuartzCore -framework OpenGL -framework CoreFoundation -framework WebKit \
  -o "$APP_OUT/Contents/MacOS/MovistX"

echo "[3/7] Bundling thinned arm64 libmpv dylib closure..."
python3 - "$IINA_FW" "$FW_OUT" "$APP_OUT/Contents/MacOS/MovistX" <<'PY'
import os, sys, shutil, subprocess

src_fw, dst_fw, bin_path = sys.argv[1], sys.argv[2], sys.argv[3]
seen = set()
queue = ["libmpv.2.dylib"]

def copy_thin(src_file, dst_file):
    real = os.path.realpath(src_file)
    info = subprocess.check_output(["lipo", "-info", real], text=True)
    if "x86_64" in info and "arm64" in info:
        subprocess.run(["lipo", "-thin", "arm64", real, "-output", dst_file], check=True)
    else:
        shutil.copy2(real, dst_file)
    os.chmod(dst_file, 0o755)

while queue:
    name = queue.pop(0)
    if name in seen:
        continue
    src = os.path.join(src_fw, name)
    if not os.path.exists(src):
        print(f"ERROR: Missing dylib {src}", file=sys.stderr)
        sys.exit(1)
    seen.add(name)
    dst = os.path.join(dst_fw, name)
    copy_thin(src, dst)
    out = subprocess.check_output(["otool", "-L", dst], text=True)
    for line in out.splitlines()[1:]:
        dep = line.strip().split(" ", 1)[0]
        if "@rpath/" in dep or "@loader_path/" in dep or src_fw in dep:
            bn = os.path.basename(dep)
            if bn not in seen and os.path.exists(os.path.join(src_fw, bn)):
                queue.append(bn)

# Ensure every bundled dylib uses @rpath id, adds @loader_path rpath, and has zero external paths
bad_refs = []
for fn in sorted(os.listdir(dst_fw)):
    if not fn.endswith(".dylib"):
        continue
    p = os.path.join(dst_fw, fn)
    subprocess.run(["install_name_tool", "-id", f"@rpath/{fn}", p], check=True)
    # Add @loader_path rpath cleanly if not present
    load_cmds = subprocess.check_output(["otool", "-l", p], text=True)
    if "@loader_path" not in load_cmds:
        subprocess.run(["install_name_tool", "-add_rpath", "@loader_path", p], check=True)
    out = subprocess.check_output(["otool", "-L", p], text=True)
    for line in out.splitlines()[1:]:
        dep = line.strip().split(" ", 1)[0]
        if dep.startswith(src_fw):
            bn = os.path.basename(dep)
            subprocess.run(["install_name_tool", "-change", dep, f"@rpath/{bn}", p], check=True)
        elif not (dep.startswith("/System/") or dep.startswith("/usr/lib/") or dep.startswith("@rpath/") or dep.startswith("@loader_path/")):
            bad_refs.append((fn, dep))

bin_deps = subprocess.check_output(["otool", "-L", bin_path], text=True)
for line in bin_deps.splitlines()[1:]:
    dep = line.strip().split(" ", 1)[0]
    if not (dep.startswith("/System/") or dep.startswith("/usr/lib/") or dep.startswith("@rpath/")):
        bad_refs.append(("MovistX", dep))

if bad_refs:
    print("ERROR: Unresolved non-system dependencies:", bad_refs, file=sys.stderr)
    sys.exit(1)

total_mb = sum(os.path.getsize(os.path.join(dst_fw, f)) for f in os.listdir(dst_fw)) / (1024 * 1024)
print(f"BUNDLED_DYLIBS={len(seen)} FRAMEWORKS_MB={total_mb:.1f} BAD_REFS=0")
PY

echo "[4/7] Generating AppIcon.icns & Info.plist..."
python3 - <<PY
import os, subprocess, zlib, struct

iconset = os.path.join("$BUILD_DIR", "AppIcon.iconset")
os.makedirs(iconset, exist_ok=True)

def make_png(size):
    w = h = size
    rows = []
    cx = cy = size / 2.0
    r = size * 0.42
    corner = size * 0.20
    ax, ay = size * 0.39, size * 0.31
    bx, by = size * 0.39, size * 0.69
    px, py = size * 0.70, size * 0.50

    def in_tri(x, y):
        def sign(x1, y1, x2, y2, x3, y3):
            return (x1 - x3) * (y2 - y3) - (x2 - x3) * (y1 - y3)
        d1 = sign(x, y, ax, ay, bx, by)
        d2 = sign(x, y, bx, by, px, py)
        d3 = sign(x, y, px, py, ax, ay)
        return not (((d1 < 0) or (d2 < 0) or (d3 < 0)) and ((d1 > 0) or (d2 > 0) or (d3 > 0)))

    for y in range(h):
        row = bytearray([0])
        for x in range(w):
            dx = max(abs(x - cx) - (r - corner), 0.0)
            dy = max(abs(y - cy) - (r - corner), 0.0)
            dist = (dx * dx + dy * dy) ** 0.5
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

cat > "$APP_OUT/Contents/Info.plist" <<PLIST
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
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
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

echo "[5/7] Bundling LT3 + rqbit & signing embedded Frameworks + MovistX.app..."
cp -f "$ROOT_DIR/Sources/lt_stream_daemon.py" "$APP_OUT/Contents/Resources/lt_stream_daemon.py"
chmod +x "$APP_OUT/Contents/Resources/lt_stream_daemon.py"
if [ -x "$ROOT_DIR/Vendor/rqbit-darwin-arm64" ]; then
  cp -f "$ROOT_DIR/Vendor/rqbit-darwin-arm64" "$APP_OUT/Contents/Resources/rqbit"
  chmod +x "$APP_OUT/Contents/Resources/rqbit"
  xattr -cr "$APP_OUT/Contents/Resources/rqbit" 2>/dev/null || true
  codesign --force --sign - "$APP_OUT/Contents/Resources/rqbit" >/dev/null 2>&1 || true
fi
for fw in "$FW_OUT"/*.dylib; do
  codesign --force --sign - "$fw" >/dev/null 2>&1
done
codesign --force --deep --sign - "$APP_OUT"
codesign --verify --deep --strict "$APP_OUT"
echo "CODESIGN_STRICT_OK"

echo "[6/7] Smoke-testing standalone MovistX.app..."
python3 - "$APP_OUT/Contents/MacOS/MovistX" <<'PY'
import os, subprocess, time, glob

bin_path = os.sys.argv[1]
diag = os.path.expanduser("~/Library/Logs/DiagnosticReports")
before = set(glob.glob(f"{diag}/*MovistX*"))
log_f = open("/tmp/mx_standalone_smoke.log", "w")
p = subprocess.Popen([bin_path], stdout=log_f, stderr=subprocess.STDOUT)
time.sleep(3.0)
subprocess.run(["osascript", "-e", 'tell application "MovistX" to quit'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    p.wait(timeout=4)
except subprocess.TimeoutExpired:
    p.kill()
log_f.close()
txt = open("/tmp/mx_standalone_smoke.log").read()
os.remove("/tmp/mx_standalone_smoke.log")
after = set(glob.glob(f"{diag}/*MovistX*"))
assert "mpv_initialize ok" in txt, f"Missing mpv_initialize ok: {txt}"
assert "gl render context attached" in txt, f"Missing gl context: {txt}"
assert len(after - before) == 0, f"Crash detected: {after - before}"
print("STANDALONE_SMOKE_OK")
PY

echo "[7/7] Creating DMG & ZIP distributables..."
cp -R "$APP_OUT" "$DMG_STAGE/MovistX.app"
ln -s /Applications "$DMG_STAGE/Applications"
cat > "$DMG_STAGE/HUONG-DAN-CAI-DAT.txt" <<'TXT'
MovistX v1.4.0 (Apple Silicon - macOS 14+)
==========================================

1. Kéo thả MovistX.app vào thư mục Applications.
2. Vì app chưa ký chứng chỉ trả phí Apple Developer, lần đầu mở nếu macOS báo
   "MovistX is damaged / cannot verify developer", hãy mở Terminal chạy đúng 1 dòng:

   xattr -cr /Applications/MovistX.app

   Sau đó mở MovistX bình thường (hoặc Chuột phải -> Open -> Open).
TXT

hdiutil create -volname "MovistX v${VERSION}" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_OUT" >/dev/null
ditto -c -k --sequesterRsrc --keepParent "$APP_OUT" "$ZIP_OUT"
rm -rf "$BUILD_DIR"

echo "PACKAGE_OK:"
ls -lh "$DMG_OUT" "$ZIP_OUT"
du -sh "$APP_OUT"
