#!/bin/zsh
# Builds the mediaremote-adapter helper (framework + self-test client) for bundling into the app.
# Output: build/adapter/{bin/mediaremote-adapter.pl, build/MediaRemoteAdapter.framework, build/MediaRemoteAdapterTestClient}
# The app's build phase copies this directory into Linked Gate AIR.app/Contents/Resources/adapter and re-signs it.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=vendor/mediaremote-adapter
OUT=build/adapter
[[ -d $SRC ]] || { echo "missing $SRC: run scripts/fetch-adapter.sh first"; exit 1; }

# Universal if the SDK can still target Intel; arm64 only otherwise.
ARCHS=(-arch arm64)
if echo 'int main(void){return 0;}' | clang -x c -arch x86_64 -o /dev/null - 2>/dev/null; then ARCHS=(-arch arm64 -arch x86_64); fi
echo "architectures: ${ARCHS[*]}"

rm -rf $OUT; mkdir -p $OUT/bin $OUT/build
cp $SRC/bin/mediaremote-adapter.pl $OUT/bin/
FW=$OUT/build/MediaRemoteAdapter.framework/Versions/A
mkdir -p $FW/Headers $FW/Resources
SRCS=("${(@f)$(sed -n '/set(ADAPTER_SOURCES/,/)/p' $SRC/CMakeLists.txt | grep -o 'src/[^ )]*\.m')}")
(cd $SRC && clang -dynamiclib -fobjc-arc -fvisibility=default $ARCHS -Iinclude -Isrc $SRCS \
  -framework Foundation -framework AppKit -framework UniformTypeIdentifiers \
  -install_name @rpath/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter -o ../../$FW/MediaRemoteAdapter)
cp $SRC/include/MediaRemoteAdapter.h $FW/Headers/
cat > $FW/Resources/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.vandenbe.MediaRemoteAdapter</string><key>CFBundleName</key><string>MediaRemoteAdapter</string><key>CFBundleExecutable</key><string>MediaRemoteAdapter</string><key>CFBundlePackageType</key><string>FMWK</string><key>CFBundleVersion</key><string>0.1.0</string></dict></plist>
PLIST
ln -sfn A $OUT/build/MediaRemoteAdapter.framework/Versions/Current
ln -sfn Versions/Current/MediaRemoteAdapter $OUT/build/MediaRemoteAdapter.framework/MediaRemoteAdapter
ln -sfn Versions/Current/Resources $OUT/build/MediaRemoteAdapter.framework/Resources
(cd $SRC && clang -fobjc-arc $ARCHS -Iinclude -Isrc src/test/main.m src/test/NowPlayingTest.m \
  -framework Foundation -framework MediaPlayer -o ../../$OUT/build/MediaRemoteAdapterTestClient 2>/dev/null)
codesign --force --deep --sign - $OUT/build/MediaRemoteAdapter.framework
codesign --force --sign - $OUT/build/MediaRemoteAdapterTestClient
lipo -archs $FW/MediaRemoteAdapter
# sanity: the adapter's own self-test must pass from this location
/usr/bin/perl $OUT/bin/mediaremote-adapter.pl "$PWD/$OUT/build/MediaRemoteAdapter.framework" "$PWD/$OUT/build/MediaRemoteAdapterTestClient" test && echo "adapter self-test: OK"
