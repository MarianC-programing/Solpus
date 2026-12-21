#!/usr/bin/env sh
# Instala fourmolu y hlint en .tools/bin con versiones y sumas SHA-256 fijadas.
# Se usa igual en local y en CI.
#
# Verificación en CADA ejecución: se compara el SHA-256 del binario instalado
# con el fijado aquí. Un binario preexistente o una caché alterada no se
# ejecuta: se descarta y se reinstala desde el archivo verificado. La salida de
# `--version` no es una prueba de nada y no se consulta.
#
# Origen de las sumas:
#   - *_SHA256 (archivo): fourmolu coincide con el digest que publica GitHub
#     para el asset; GitHub no publica digest de hlint, y su suma se fijó en la
#     primera descarga.
#   - *_BIN_SHA256 (binario): calculado en una extracción limpia del archivo
#     verificado (auditoría run-1, 2026-12-17).
#
# Para actualizar una versión: cambiar versión y sumas, revisar el changelog y
# pasar `fourmolu --mode check` y `hlint` sobre todo el repositorio.
set -eu

FOURMOLU_VERSION="0.21.0.0"
FOURMOLU_SHA256="aadf6931653df7b96f52014cf8eb4285a3e8778cd0b531499fc3ee013e1e00c7"
FOURMOLU_BIN_SHA256="218bd151e143b95a1f08f875d8b6db17008dea469ea41355b1050f9a0e365dbc"
FOURMOLU_URL="https://github.com/fourmolu/fourmolu/releases/download/v${FOURMOLU_VERSION}/fourmolu-${FOURMOLU_VERSION}-linux-x86_64.zip"

HLINT_VERSION="3.10"
HLINT_SHA256="ccabc8802a58154699a3583b8dddc5ea2e6d65753a62c45c0e80088ebb16b42b"
HLINT_BIN_SHA256="fcc3f483a2b00311232bbc73020f27c6820fdd6563ab8a8663e1c9cea6781021"
HLINT_URL="https://github.com/ndmitchell/hlint/releases/download/v${HLINT_VERSION}/hlint-${HLINT_VERSION}-x86_64-linux.tar.gz"

root=$(cd "$(dirname "$0")/.." && pwd)
bin="$root/.tools/bin"

# .tools contiene binarios que se ejecutan: no puede venir del repositorio.
if [ -n "$(git -C "$root" ls-files -- .tools 2>/dev/null)" ]; then
  echo ".tools no debe estar versionado en git" >&2
  exit 1
fi

mkdir -p "$bin"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

download() { # url destino suma
  curl --proto '=https' --tlsv1.2 -fsSL -o "$2" "$1"
  echo "$3  $2" | sha256sum -c - >/dev/null || {
    echo "Suma SHA-256 inválida para $1" >&2
    exit 1
  }
}

verified() { # binario suma
  [ -x "$1" ] && [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]
}

check_installed() { # binario suma
  verified "$1" "$2" || {
    echo "El binario instalado no coincide con la suma fijada: $1" >&2
    exit 1
  }
}

if verified "$bin/fourmolu" "$FOURMOLU_BIN_SHA256"; then
  echo "fourmolu $FOURMOLU_VERSION ya instalado y verificado"
else
  echo "Instalando fourmolu $FOURMOLU_VERSION"
  download "$FOURMOLU_URL" "$tmp/fourmolu.zip" "$FOURMOLU_SHA256"
  rm -f "$bin/fourmolu"
  unzip -q -j -o "$tmp/fourmolu.zip" "*/fourmolu" -d "$bin"
  chmod +x "$bin/fourmolu"
  check_installed "$bin/fourmolu" "$FOURMOLU_BIN_SHA256"
fi

if verified "$bin/hlint" "$HLINT_BIN_SHA256"; then
  echo "hlint $HLINT_VERSION ya instalado y verificado"
else
  echo "Instalando hlint $HLINT_VERSION"
  download "$HLINT_URL" "$tmp/hlint.tar.gz" "$HLINT_SHA256"
  tar -xzf "$tmp/hlint.tar.gz" -C "$tmp"
  rm -f "$bin/hlint"
  cp "$tmp/hlint-${HLINT_VERSION}/hlint" "$bin/hlint"
  chmod +x "$bin/hlint"
  check_installed "$bin/hlint" "$HLINT_BIN_SHA256"
fi

"$bin/fourmolu" --version | head -1
"$bin/hlint" --version | head -1
