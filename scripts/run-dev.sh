#!/bin/zsh
# Compila, firma con un certificado local estable y abre TermHub.
#
# El Keychain recuerda "Permitir siempre" por equipo de desarrollador (Team ID). Sin
# Team ID (binario sin firmar o con un certificado autofirmado) lo recuerda por hash
# del binario, que cambia en cada `swift build`: tras cada compilación vuelve a pedir
# la contraseña de la Mac. Con un certificado "Apple Development" (gratis con un
# Apple ID en Xcode → Settings → Accounts → Manage Certificates) el permiso se
# conserva entre compilaciones.
#
# Certificado: TERMHUB_SIGN_IDENTITY, o el primer "Apple Development"/"Developer ID".
set -euo pipefail
repo=${0:A:h:h}
swift build --package-path "$repo"
binary="$(swift build --package-path "$repo" --show-bin-path)/TermHub"
identity=${TERMHUB_SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
  | awk -F'"' '/"(Apple Development|Developer ID Application):/ {print $2; exit}')}
if [[ -z $identity ]]; then
  print -u2 "Sin certificado Apple Development: se abre sin firmar y el Keychain volverá a pedir permiso tras cada compilación."
else
  codesign --force --sign "$identity" --identifier dev.termhub.TermHub "$binary"
  print "Firmado con «$identity»."
fi
exec "$binary"
