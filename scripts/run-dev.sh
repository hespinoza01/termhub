#!/bin/zsh
# Compila, firma con un certificado local estable y abre TermHub.
#
# Sin firma, cada `swift build` produce un binario distinto y el Keychain vuelve a
# pedir la contraseña de la Mac para leer las llaves y contraseñas guardadas. Firmado
# con el mismo certificado, "Permitir siempre" vale para todas las compilaciones.
#
# Certificado: TERMHUB_SIGN_IDENTITY, o el primero de `security find-identity -p codesigning`.
set -euo pipefail
repo=${0:A:h:h}
swift build --package-path "$repo"
binary="$(swift build --package-path "$repo" --show-bin-path)/TermHub"
identity=${TERMHUB_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' 'NR==1 && /"/ {print $2}')}
if [[ -z $identity ]]; then
  print -u2 "Sin certificado de firma: se abre sin firmar (el Keychain preguntará tras cada compilación)."
else
  codesign --force --sign "$identity" --identifier dev.termhub.TermHub "$binary"
  print "Firmado con «$identity»."
fi
exec "$binary"
