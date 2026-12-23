#!/bin/sh
# Needs clang and ld64.lld 18+, dpkg-deb and an iPhoneOS14.5 SDK (github.com/theos/sdks).
set -eu
cd "$(dirname "$0")"
: "${SDK:?set SDK to the path of iPhoneOS14.5.sdk}"
clang -target arm64-apple-ios12.0 -isysroot "$SDK" -fobjc-arc -fblocks -Os -Wall -Wextra -Wno-unused-parameter -Werror -c src/Tweak.m -o Tweak.o
ld64.lld-18 -arch arm64 -platform_version ios 12.0 14.5 -syslibroot "$SDK" -dylib -no_fixup_chains -adhoc_codesign \
  -install_name @rpath/WAMsgFix.dylib -lobjc -lSystem -framework Foundation -framework CoreFoundation Tweak.o -o WAMsgFix.dylib
python3 finish.py WAMsgFix.dylib
for v in rootful rootless; do
  case $v in rootful) a=iphoneos-arm; p= ; fw="firmware (>= 12.0)" ;; rootless) a=iphoneos-arm64; p=/var/jb ; fw="firmware (>= 15.0)" ;; esac
  d=$(mktemp -d); chmod 755 "$d"; t="$d$p/Library/MobileSubstrate/DynamicLibraries"
  mkdir -p "$t" "$d/DEBIAN"
  install -m755 WAMsgFix.dylib "$t/"
  echo '{ Filter = { Bundles = ( "net.whatsapp.WhatsApp", "net.whatsapp.WhatsApp.ServiceExtension", "net.whatsapp.WhatsApp.NotificationExtension", "net.whatsapp.WhatsApp.Intents", "net.whatsapp.WhatsApp.ShareExtension", "net.whatsapp.WhatsApp.WidgetExtension", "net.whatsapp.WhatsApp.BroadcastUploadExtension" ); }; }' > "$t/WAMsgFix.plist"
  cat > "$d/DEBIAN/control" <<END
Package: uk.551.wamsgfix
Name: WAMsgFix
Version: 1.0.3
Architecture: $a
Maintainer: 551.UK
Section: Tweaks
Depends: mobilesubstrate, $fw
Conflicts: uk.551.watextcompat, uk.551.wareporttoken, uk.551.watokenfix
Description: Fixes ordinary messages stuck on one tick in WhatsApp Messenger 25.1.80 by sending a current reporting token version, with a send-queue watchdog.
END
  dpkg-deb -Zxz --root-owner-group --build "$d" "WAMsgFix_1.0.3_$v.deb" >/dev/null
  rm -rf "$d"
done
