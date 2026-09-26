#!/bin/zsh
# Kullanım: ./build.sh          -> "dist/Disk Avcısı.app"
#           ./build.sh install  -> ayrıca /Applications içine kopyalar
set -e
cd "$(dirname "$0")"
APP="dist/Disk Avcısı.app"
rm -rf dist build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/DiskAvcisi.iconset
cp DiskAvcisi.swift IconGenerator.swift build/
swiftc -O build/DiskAvcisi.swift -o "$APP/Contents/MacOS/DiskAvcisi" -framework Cocoa -framework Quartz
swiftc build/IconGenerator.swift -o build/IconGenerator -framework Cocoa
build/IconGenerator build/icon-1024.png
for size in 16 32 128 256 512; do
	sips -z "$size" "$size" build/icon-1024.png --out "build/DiskAvcisi.iconset/icon_${size}x${size}.png" >/dev/null
	double=$((size * 2))
	sips -z "$double" "$double" build/icon-1024.png --out "build/DiskAvcisi.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns build/DiskAvcisi.iconset -o "$APP/Contents/Resources/DiskAvcisi.icns"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null
if [[ "$1" == "install" ]]; then
	rm -rf "/Applications/Disk Avcısı.app"
	cp -R "$APP" /Applications/
	echo "Yüklendi: /Applications/Disk Avcısı.app"
fi
echo "Hazır: $APP"
