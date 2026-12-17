#!/usr/bin/env sh
# Instala solana-test-validator (Agave) en .tools/agave con versión y sumas
# SHA-256 fijadas. Se usa igual en local y en CI.
#
# Verificación en CADA ejecución (no solo al instalar): se calcula el digest de
# todo el árbol instalado (nombres y contenido) y se compara con el fijado
# aquí. Un directorio preexistente o una caché alterada no se ejecuta: se
# descarta y se reinstala desde el archivo verificado. El archivo VERSION no es
# una prueba de nada y no se consulta.
#
# Origen de las sumas:
#   - AGAVE_SHA256: coincide con el digest que publica GitHub para el asset
#     (API de releases de anza-xyz/agave).
#   - AGAVE_TREE_SHA256: digest del árbol extraído de ese archivo (14 archivos),
#     calculado en una extracción limpia (auditoría run-1, 2026-12-17).
#
# Para actualizar la versión: cambiar versión y las dos sumas, revisar el
# changelog y ejecutar la integración (`SOLANA_INTEGRATION=1 cabal test
# solpus-client:test:integration`).
set -eu

AGAVE_VERSION="4.4.1"
AGAVE_SHA256="5b0f0fc7e4eedace05f6455de00aa1f2f3d1642068f1e8d50760ba49112c3941"
AGAVE_TREE_SHA256="5320f66dcbe68b363d631723bc4e9dc87f4c6a95cf767855d3fc1a9e831d879b"
AGAVE_URL="https://github.com/anza-xyz/agave/releases/download/v${AGAVE_VERSION}/solana-release-x86_64-unknown-linux-gnu.tar.bz2"

root=$(cd "$(dirname "$0")/.." && pwd)
dest="$root/.tools/agave"
validator="$dest/bin/solana-test-validator"

# .tools contiene binarios que se ejecutan: no puede venir del repositorio.
if [ -n "$(git -C "$root" ls-files -- .tools 2>/dev/null)" ]; then
  echo ".tools no debe estar versionado en git" >&2
  exit 1
fi

# Digest del árbol: nombres y contenido, en orden estable, sin VERSION.
tree_digest() {
  (cd "$1" && find . -type f ! -name VERSION -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}

if [ -x "$validator" ] && [ "$(tree_digest "$dest")" = "$AGAVE_TREE_SHA256" ]; then
  echo "agave $AGAVE_VERSION ya instalado y verificado"
else
  echo "Instalando agave $AGAVE_VERSION"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  curl --proto '=https' --tlsv1.2 -fsSL -o "$tmp/agave.tar.bz2" "$AGAVE_URL"
  echo "$AGAVE_SHA256  $tmp/agave.tar.bz2" | sha256sum -c - >/dev/null || {
    echo "Suma SHA-256 inválida para $AGAVE_URL" >&2
    exit 1
  }
  mkdir "$tmp/extract"
  tar -xjf "$tmp/agave.tar.bz2" -C "$tmp/extract" --strip-components=1
  if [ "$(tree_digest "$tmp/extract")" != "$AGAVE_TREE_SHA256" ]; then
    echo "El árbol extraído no coincide con el digest fijado" >&2
    exit 1
  fi
  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")"
  mv "$tmp/extract" "$dest"
  echo "$AGAVE_VERSION" >"$dest/VERSION"
fi

"$validator" --version | head -1
echo "SOLANA_TEST_VALIDATOR=$validator"
