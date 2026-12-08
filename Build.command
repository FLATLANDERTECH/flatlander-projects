#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
out="${1:-$PWD/build}"
(( $# == 0 )) || shift
mkdir -p "$out"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/flatlander-build.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
sdk=$(xcrun --show-sdk-path)
# The CLT 27 SDK ships SwiftUI macros separately with Xcode. Its bundled 26 SDK supports the same deployment target.
compat="${sdk:h}/MacOSX26.sdk"
[[ -d "$compat" ]] && sdk="$compat"
flags=(-import-objc-header Sources/FinderInsertion.h -sdk "$sdk" -swift-version 5 -target arm64-apple-macos13.0 -module-cache-path "$scratch/modules")
core=(Sources/{Workflow,Routing,FinderFavorite,OBSRecording,Journal,Transfer,Handover,Engine}.swift)
xcrun swiftc "${flags[@]}" -D TESTING "${core[@]}" Tests/DirectRouting.swift Tests/main.swift -o "$scratch/checks"
"$scratch/checks" "$@"
app="$scratch/Flatlander Projects.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
xcrun swiftc "${flags[@]}" -O Sources/*.swift -o "$app/Contents/MacOS/FlatlanderProjects"
codesign --force --sign - --identifier com.flatlander.projects "$app"
codesign --verify --strict --verbose=2 "$app"
if [[ -e "$out/Flatlander Projects.app" ]]; then
  print -u2 "A bundle already exists at $out/Flatlander Projects.app. Choose a fresh output directory."
  exit 1
fi
ditto "$app" "$out/Flatlander Projects.app"
print "Built $out/Flatlander Projects.app"
