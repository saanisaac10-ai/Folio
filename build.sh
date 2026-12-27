#!/bin/zsh
# Builds Folio.app next to this script. Needs only Apple's Command Line Tools.
set -e; cd "${0:A:h}"
A="${OUT:-Folio.app}"; rm -rf "$A"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp Info.plist "$A/Contents/"; cp Folio.icns "$A/Contents/Resources/"
python3 - "$A/Contents/Resources/index.html" <<'P'
import sys
s=open('web/index.html',encoding='utf-8').read(); assert s.count('/*TAILWIND*/')==1
open(sys.argv[1],'w',encoding='utf-8').write(s.replace('/*TAILWIND*/',open('web/tailwind.css',encoding='utf-8').read()))
P
swiftc -O ${=FLAGS} -target "$(uname -m)-apple-macos14.0" Sources/main.swift -o "$A/Contents/MacOS/Folio"
codesign --force --sign - "$A"
