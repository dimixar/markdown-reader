#!/bin/bash
# Package the locally signed Release product after make check. Move (don't
# duplicate) Xcode's app so Finder won't keep selecting a second build.
set -euo pipefail
cd "$(dirname "$0")/.."
products=.artifacts/DerivedData/Build/Products/Release
name='Markdown Reader.app'
version=$(plutil -extract CFBundleShortVersionString raw -o - "$products/$name/Contents/Info.plist")
archive="dist/Markdown Reader $version.zip"
mkdir -p dist
for destination in "dist/$name" "$archive"; do
    if [[ -e "$destination" || -L "$destination" ]]; then
        echo "Already exists: $destination. Move the previous build before packaging." >&2
        exit 1
    fi
done
stage=.artifacts/package-release
mkdir "$stage"
app="$stage/$name"
preview="$app/Contents/PlugIns/MarkdownPreview.appex"
mv "$products/$name" "$app"

# Both hosts use Latin Modern Math only. The stock SwiftPM bundle includes
# eleven additional fonts and a conversion script; retain all license files.
for host in "$app" "$preview"; do
    fonts="$host/Contents/Resources/SwiftMath_SwiftMath.bundle/Contents/Resources/mathFonts.bundle"
    test -s "$fonts/latinmodern-math.otf"
    test -s "$fonts/latinmodern-math.plist"
    for file in "$fonts"/*.otf "$fonts"/*.plist "$fonts"/math_table_to_plist.py; do
        case "${file##*/}" in
            latinmodern-math.otf|latinmodern-math.plist) ;;
            *) rm -f "$file" ;;
        esac
    done
    xcrun strip -x "$host/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$host/Contents/Info.plist")"
done
codesign -f -s - --entitlements Preview/Preview.entitlements "$preview"
codesign -f -s - "$app"
codesign --verify --deep --strict --verbose=2 "$app"
# Run the offscreen tests against the actual reduced resource bundle, not the
# developer checkout or the full SwiftPM build product.
cp "$products/ReaderTests" "$stage/ReaderTests"
ditto "$app/Contents/Resources/SwiftMath_SwiftMath.bundle" "$stage/SwiftMath_SwiftMath.bundle"
"$stage/ReaderTests" "$PWD/.artifacts"
rm -r "$stage/SwiftMath_SwiftMath.bundle" "$stage/ReaderTests"
ditto -c -k --norsrc --keepParent "$app" "$archive"
mv "$app" dist/
rmdir "$stage"
du -sh "dist/$name" "$archive"
