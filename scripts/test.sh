#!/bin/sh
# Runs `swift test`. With only the Command Line Tools installed (no Xcode),
# SwiftPM does not find Swift Testing by itself, so point it at the copy the
# Command Line Tools ship. With Xcode selected, the plain command is used.
set -e
CLT=/Library/Developer/CommandLineTools/Library/Developer
case "$(xcode-select -p 2>/dev/null)" in
  /Library/Developer/CommandLineTools)
    exec swift test \
      -Xswiftc -F -Xswiftc "$CLT/Frameworks" \
      -Xlinker -F -Xlinker "$CLT/Frameworks" \
      -Xlinker -rpath -Xlinker "$CLT/Frameworks" \
      -Xlinker -rpath -Xlinker "$CLT/usr/lib" "$@" ;;
  *) exec swift test "$@" ;;
esac
