#!/bin/zsh
# Compila TermHub en release, arma TermHub.app (ícono, Info.plist y recursos), lo firma
# con el certificado local y lo instala en /Applications.
#
# Uso: scripts/build-app.sh [--no-install]
# Certificado: TERMHUB_SIGN_IDENTITY, o el primer "Apple Development"/"Developer ID"
# (el mismo que scripts/run-dev.sh, así el Keychain no vuelve a pedir permiso).
# Todo lo generado queda en dist/ (ignorado por git); una versión instalada anterior
# se manda a la Papelera.
set -euo pipefail
repo=${0:A:h:h}
install=1
[[ ${1:-} == --no-install ]] && install=0

version=0.3.0
build=$(git -C "$repo" rev-list --count HEAD)
identifier=dev.termhub.TermHub
dist="$repo/dist"
app="$dist/TermHub.app"
work="$dist/work"

swift build --package-path "$repo" -c release
bin=$(swift build --package-path "$repo" -c release --show-bin-path)

# dist/ desde cero: está en .gitignore, así que `git clean -X` lo vacía.
mkdir -p "$dist"
git -C "$repo" clean -fdqX -- dist

# Ícono: PNG de 1024 → iconset → icns.
icon_png="$repo/Resources/App/AppIcon.png"
[[ -f $icon_png ]] || swift "$repo/scripts/make-icon.swift" "$icon_png"
iconset="$work/AppIcon.iconset"
mkdir -p "$iconset"
for px in 16 32 128 256 512; do
  sips -z $px $px "$icon_png" --out "$iconset/icon_${px}x${px}.png" >/dev/null
  sips -z $((px * 2)) $((px * 2)) "$icon_png" --out "$iconset/icon_${px}x${px}@2x.png" >/dev/null
done

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp "$bin/TermHub" "$app/Contents/MacOS/TermHub"
# Recursos de SwiftPM: el accessor de release los busca en Bundle.main.resourceURL.
for bundle in "$bin"/*.bundle; do
  cp -R "$bundle" "$app/Contents/Resources/"
done

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>TermHub</string>
  <key>CFBundleDisplayName</key><string>TermHub</string>
  <key>CFBundleIdentifier</key><string>$identifier</string>
  <key>CFBundleExecutable</key><string>TermHub</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>CFBundleDevelopmentRegion</key><string>es</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>TermHub se conecta por SSH a servidores de tu red local.</string>
</dict>
</plist>
PLIST

identity=${TERMHUB_SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
  | awk -F'"' '/"(Apple Development|Developer ID Application):/ {print $2; exit}')}
if [[ -z $identity ]]; then
  print -u2 "Sin certificado Apple Development: no se puede firmar."
  exit 1
fi
# Bundles de recursos con Info.plist se firman antes que la app (sin --deep).
for bundle in "$app/Contents/Resources"/*.bundle; do
  if [[ -f $bundle/Contents/Info.plist || -f $bundle/Info.plist ]]; then
    codesign --force --sign "$identity" "$bundle"
  fi
done
codesign --force --sign "$identity" --identifier "$identifier" "$app"
codesign --verify --strict --verbose=2 "$app"
print "Firmado con «$identity»: $app"

if (( install )); then
  if pgrep -xq TermHub; then
    print -u2 "TermHub está abierto: ciérralo antes de instalar."
    exit 1
  fi
  if [[ -d /Applications/TermHub.app ]]; then
    mv /Applications/TermHub.app "$HOME/.Trash/TermHub $(date +%Y%m%d-%H%M%S).app"
  fi
  ditto "$app" /Applications/TermHub.app
  # Que Finder y el Dock tomen el ícono nuevo.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f /Applications/TermHub.app
  print "Instalado en /Applications/TermHub.app"
fi
