#!/bin/sh
# Needs clang and ld64.lld 18+, dpkg-deb and an iPhoneOS14.5 SDK (github.com/theos/sdks).
set -eu
cd "$(dirname "$0")"
: "${SDK:?set SDK to the path of iPhoneOS14.5.sdk}"
for f in Tweak Version; do
  clang -target arm64-apple-ios12.0 -isysroot "$SDK" -fobjc-arc -fblocks -Os -Wall -Wextra -Wno-unused-parameter -Werror -c src/$f.m -o $f.o
done
ld64.lld-18 -arch arm64 -platform_version ios 12.0 14.5 -syslibroot "$SDK" -dylib -no_fixup_chains -adhoc_codesign \
  -install_name @rpath/WAMsgFix.dylib -lobjc -lSystem -framework Foundation -framework CoreFoundation -framework UIKit Tweak.o Version.o -o WAMsgFix.dylib
python3 finish.py WAMsgFix.dylib
# Memory fix (upstream 2.0 memory/Memory.m, MIT): runningboardd jetsam limit for ServiceExtension.
clang -target arm64-apple-ios13.0 -isysroot "$SDK" -fobjc-arc -Os -Wall -Wextra -Werror -c memory/Memory.m -o Memory.o
ld64.lld-18 -arch arm64 -platform_version ios 13.0 14.5 -syslibroot "$SDK" -dylib -no_fixup_chains -adhoc_codesign   -install_name @rpath/WAMsgFixMemory.dylib -lSystem Memory.o -o MemoryArm64.dylib
if command -v llvm-lipo-18 >/dev/null 2>&1; then llvm-lipo-18 -create MemoryArm64.dylib memory/rootful-arm64e.dylib -output MemoryRootful.dylib; else cp MemoryArm64.dylib MemoryRootful.dylib; echo WARN_NO_LIPO_USING_ARM64_ONLY; fi
for v in rootful rootless; do
  case $v in rootful) a=iphoneos-arm; p= ; fw="firmware (>= 12.0)" ;; rootless) a=iphoneos-arm64; p=/var/jb ; fw="firmware (>= 15.0)" ;; esac
  d=$(mktemp -d); chmod 755 "$d"; t="$d$p/Library/MobileSubstrate/DynamicLibraries"
  mkdir -p "$t" "$d/DEBIAN"
  install -m755 WAMsgFix.dylib "$t/"
  case $v in rootful) m=MemoryRootful.dylib ;; rootless) m=memory/rootless.dylib ;; esac
  install -m755 "$m" "$t/WAMsgFixMemory.dylib"
  echo '{ Filter = { Executables = ( "runningboardd" ); }; }' > "$t/WAMsgFixMemory.plist"
  install -m755 postinst "$d/DEBIAN/postinst"
  echo '{ Filter = { Bundles = ( "net.whatsapp.WhatsApp", "net.whatsapp.WhatsApp.ServiceExtension", "net.whatsapp.WhatsApp.NotificationExtension", "net.whatsapp.WhatsApp.Intents", "net.whatsapp.WhatsApp.ShareExtension", "net.whatsapp.WhatsApp.WidgetExtension", "net.whatsapp.WhatsApp.BroadcastUploadExtension", "net.whatsapp.WhatsAppSMB", "net.whatsapp.WhatsAppSMB.ServiceExtension", "net.whatsapp.WhatsAppSMB.NotificationExtension", "net.whatsapp.WhatsAppSMB.Intents", "net.whatsapp.WhatsAppSMB.ShareExtension", "net.whatsapp.WhatsAppSMB.WidgetExtension", "net.whatsapp.WhatsAppSMB.BroadcastUploadExtension" ); }; }' > "$t/WAMsgFix.plist"
  cat > "$d/DEBIAN/control" <<END
Package: uk.551.wamsgfix
Name: WAMsgFix
Version: 1.0.18
Architecture: $a
Maintainer: 551.UK
Section: Tweaks
Depends: mobilesubstrate, $fw
Conflicts: uk.551.watextcompat, uk.551.wareporttoken, uk.551.watokenfix
Description: fixes one tick, grey clock and notifications on older whatsapp
END
  dpkg-deb -Zxz --root-owner-group --build "$d" "WAMsgFix_1.0.18_$v.deb" >/dev/null
  rm -rf "$d"
done
