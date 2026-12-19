#!/bin/bash
# Compila MacDiag.app: la ventana y la herramienta de línea de órdenes son el mismo ejecutable.
# Uso: ./compilar.sh                → compila, firma e instala en /Applications
#      ./compilar.sh --sin-instalar → solo la deja en .build/MacDiag.app
# Los datos están aparte, en ~/Library/Application Support/MacDiag, y no se tocan.
set -euo pipefail
cd "$(dirname "$0")"
VERSION="1.0.4"
APP=".build/MacDiag.app"
INSTALADA="/Applications/MacDiag.app"

echo "▸ Compilando…"
swift build -c release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/es.lproj"  # menús del sistema en castellano
cp "$(swift build -c release --show-bin-path)/macdiag" "$APP/Contents/MacOS/MacDiag"
strip -S "$APP/Contents/MacOS/MacDiag"  # sin las rutas de este Mac que deja el enlazador
ICONOS="$(mktemp -d)"
trap 'rm -rf "$ICONOS"' EXIT
mkdir "$ICONOS/MacDiag.iconset"
swift icono.swift "$ICONOS/MacDiag.iconset"
iconutil -c icns "$ICONOS/MacDiag.iconset" -o "$APP/Contents/Resources/MacDiag.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>MacDiag</string>
  <key>CFBundleDisplayName</key><string>MacDiag</string>
  <key>CFBundleIdentifier</key><string>eus.macdiag.app</string>
  <key>CFBundleExecutable</key><string>MacDiag</string>
  <key>CFBundleIconFile</key><string>MacDiag</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleDevelopmentRegion</key><string>es</string>
  <key>CFBundleLocalizations</key><array><string>es</string></array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# La barra de menús: otra app con el mismo ejecutable, dentro de la principal, sin icono en el Dock.
BARRA="Contents/Library/LoginItems/MacDiagBarra.app"
mkdir -p "$APP/$BARRA/Contents/MacOS" "$APP/$BARRA/Contents/Resources/es.lproj"
cp "$APP/Contents/MacOS/MacDiag" "$APP/$BARRA/Contents/MacOS/MacDiagBarra"
cp "$APP/Contents/Resources/MacDiag.icns" "$APP/$BARRA/Contents/Resources/"
cp "$APP/Contents/Info.plist" "$APP/$BARRA/Contents/Info.plist"
for CAMBIO in "Set :CFBundleName MacDiagBarra" "Set :CFBundleDisplayName MacDiag (barra de menús)" \
              "Set :CFBundleIdentifier eus.macdiag.barra" "Set :CFBundleExecutable MacDiagBarra" "Add :LSUIElement bool true"; do
  /usr/libexec/PlistBuddy -c "$CAMBIO" "$APP/$BARRA/Contents/Info.plist"
done

# Firma: Apple Development, si no el autofirmado «MacDiag», si no ad hoc. MACDIAG_SIGN_IDENTITY fuerza otra.
FIRMA="${MACDIAG_SIGN_IDENTITY:-}"
IDENTIDADES="$(security find-identity -v -p codesigning)"
[[ -z "$FIRMA" ]] && FIRMA="$(awk -F'"' '/Apple Development:/{print $2; exit}' <<<"$IDENTIDADES")"
[[ -z "$FIRMA" ]] && grep -q '"MacDiag"' <<<"$IDENTIDADES" && FIRMA="MacDiag"
if [[ -z "$FIRMA" ]]; then
  echo "  ⚠ Sin certificado: firma ad hoc; macOS volverá a pedir los permisos tras cada compilación"
  FIRMA="-"
fi
{ codesign --force -s "$FIRMA" "$APP/$BARRA" && codesign --force -s "$FIRMA" "$APP"; } || { echo "✗ No se ha podido firmar con «$FIRMA»"; exit 1; }
codesign --verify --deep "$APP"

if [[ "${1:-}" == "--sin-instalar" ]]; then
  echo "✓ Compilada en $PWD/$APP (sin instalar)"
  exit 0
fi

# También para una prueba lanzada por la app: es el mismo ejecutable.
if pgrep -f "^$INSTALADA/Contents/MacOS/MacDiag" >/dev/null; then
  echo "✗ MacDiag está abierta: ciérrala (⌘Q) y vuelve a ejecutarlo. No se ha instalado nada."
  exit 1
fi
# Primero la copia entera y comprobada: si algo falla, la instalada sigue ahí.
NUEVA="$INSTALADA.nueva"
trap 'rm -rf "$ICONOS" "$NUEVA"' EXIT
rm -rf "$NUEVA"
ditto "$APP" "$NUEVA"
codesign --verify --deep "$NUEVA"
# La barra no guarda nada: se cierra sola y, si estaba, se vuelve a abrir.
# Abierta al iniciar sesión, macOS le da como nombre su identificador en vez de la ruta.
PROCESO_BARRA="^($INSTALADA/$BARRA/|eus\.macdiag\.barra$)"
INTENTOS=0
BARRA_ABIERTA="$(pgrep -f "$PROCESO_BARRA" || true)"
[[ -n "$BARRA_ABIERTA" ]] && { kill $BARRA_ABIERTA || true; }  # puede haberse cerrado sola
while pgrep -f "$PROCESO_BARRA" >/dev/null && (( INTENTOS++ < 25 )); do sleep 0.2; done
VIEJA="$INSTALADA.vieja"
rm -rf "$VIEJA"
[[ -d "$INSTALADA" ]] && mv "$INSTALADA" "$VIEJA"
if ! { mv "$NUEVA" "$INSTALADA" && codesign --verify --deep "$INSTALADA"; }; then
  rm -rf "$INSTALADA"
  [[ -d "$VIEJA" ]] && mv "$VIEJA" "$INSTALADA"
  echo "✗ No se ha podido instalar; sigue la versión anterior"
  exit 1
fi
rm -rf "$VIEJA"
if [[ -n "$BARRA_ABIERTA" ]]; then
  # Si se abre al iniciar sesión, la reabre launchd; si no, se abre como una app más. Con -k: macOS puede haber reabierto
  # ya la versión anterior mientras se cambiaba.
  launchctl kickstart -k "gui/$(id -u)/eus.macdiag.barra" 2>/dev/null || open -g "$INSTALADA/$BARRA" \
    || echo "  ⚠ No se ha podido volver a abrir la barra"
fi
echo "✓ Instalada en $INSTALADA"
