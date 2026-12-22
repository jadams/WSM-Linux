#!/usr/bin/env bash
# Repackages the release AppImage with the runtime libraries this host lacks (webkit2gtk-4.1 and
# its dependency closure, plus 7zip), taken from an Arch container: Arch is what the release is
# built on, so the libraries match what the binaries were linked against. Needs podman or docker.
#   bash packaging/repack-appimage.sh [path/to/WSML-x86_64.AppImage]
#   -> dist/WSML-x86_64-bundled.AppImage
# Only libraries whose soname this host's ld.so cache lacks are bundled, so the result is tuned
# to the machine that builds it; build it on the oldest host it must run on.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$ROOT/build/repack"
TOOLS_DIR="$ROOT/cache/tools"
OUT="$ROOT/dist/WSML-x86_64-bundled.AppImage"
ENGINE="$(command -v podman || command -v docker)" || { echo "[repack] need podman or docker" >&2; exit 1; }
RELEASE_URL="https://github.com/akitaonrails/WSM-Linux/releases/latest/download"

mkdir -p "$WORK" "$TOOLS_DIR" "$ROOT/dist"

SRC="${1:-$WORK/WSML-x86_64.AppImage}"
if [[ -z "${1:-}" ]]; then
    echo "[repack] Downloading the latest release AppImage..."
    curl -fL --retry 3 -o "$SRC" "$RELEASE_URL/WSML-x86_64.AppImage"
    curl -fL --retry 3 -o "$SRC.sha256" "$RELEASE_URL/WSML-x86_64.AppImage.sha256"
    (cd "$WORK" && sha256sum -c WSML-x86_64.AppImage.sha256)
fi
SRC="$(realpath "$SRC")"

APPIMAGETOOL="$TOOLS_DIR/appimagetool-x86_64.AppImage"
if [[ ! -x "$APPIMAGETOOL" ]]; then
    curl -fL --retry 3 -o "$APPIMAGETOOL.part" \
        "https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage"
    chmod +x "$APPIMAGETOOL.part" && mv "$APPIMAGETOOL.part" "$APPIMAGETOOL"
fi

echo "[repack] Extracting $SRC..."
rm -rf "$WORK/squashfs-root" "$WORK/extra"
mkdir -p "$WORK/extra"
chmod +x "$SRC"
(cd "$WORK" && "$SRC" --appimage-extract >/dev/null)
APPDIR="$WORK/squashfs-root"
[[ -x "$APPDIR/usr/bin/wsml-manager" ]] || { echo "[repack] not a WSML AppImage: $SRC" >&2; exit 1; }

# Sonames the host already provides; everything else in the closure gets bundled.
ldconfig -p | awk 'NR>1 {print $1}' | sort -u > "$WORK/extra/host-sonames.txt"

echo "[repack] Collecting webkit2gtk-4.1, 7zip and QEMU's libraries from an Arch container..."
# Rootless podman maps container root to this user already; docker needs the files handed back.
OWNER=""; [[ "$ENGINE" == *docker ]] && OWNER="$(id -u):$(id -g)"
"$ENGINE" run --rm -e OWNER="$OWNER" -v "$WORK/extra:/out" -v "$APPDIR/usr:/app:ro" docker.io/library/archlinux:latest bash -euc '
    pacman -Syu --noconfirm --needed webkit2gtk-4.1 7zip >/dev/null
    mkdir -p /out/lib /out/bin
    cp -a /usr/lib/webkit2gtk-4.1 /out/lib/
    cp -L /usr/lib/7zip/7z /usr/lib/7zip/7z.so /out/bin/ 2>/dev/null || cp -L "$(command -v 7z)" /out/bin/
    elves() { find /app/bin /app/share/wsml/reims-ctl/qemu/current/bin /app/share/wsml/reims-ctl/qemu/current/libexec \
                   /usr/lib/webkit2gtk-4.1 /out/bin -type f -exec sh -c "head -c4 \"\$1\" | grep -q ELF && echo \"\$1\"" _ {} \; 2>/dev/null; }
    deps() { elves | while read -r f; do LD_LIBRARY_PATH=/app/lib ldd "$f" 2>/dev/null; done; }
    # The release QEMU expects some libraries from an Arch host (spice, slirp, fdt, cacard...):
    # install whichever packages own the sonames nothing here provides.
    missing="$(deps | awk "\$3 == \"not\" {print \$1}" | sort -u)"
    if [ -n "$missing" ]; then
        pacman -Fy >/dev/null
        pkgs="$(for so in $missing; do pacman -Fq "usr/lib/$so" | head -1; done | sort -u)"
        echo "[repack] installing for QEMU: $pkgs"
        pacman -S --noconfirm --needed $pkgs >/dev/null
    fi
    # Dependency closure of everything above, minus what the host or the AppImage already has.
    deps | awk "\$2 == \"=>\" && \$3 ~ /^\\/(usr|lib)/ {print \$1, \$3}" | sort -u |
        while read -r so path; do
            case "$so" in *ld-linux*|libc.so*|libm.so*|libdl.so*|libpthread.so*|librt.so*|libresolv.so*) continue ;; esac
            grep -qxF "$so" /out/host-sonames.txt || cp -L "$path" "/out/lib/$so"
        done
    # WebKit finds its helper processes at a compiled-in /usr/lib/webkit2gtk-4.1; make it the
    # same-length relative path ././/lib/webkit2gtk-4.1, which the manager wrapper resolves by
    # starting in $APPDIR/usr.
    lib=/out/lib/libwebkit2gtk-4.1.so.0
    [ -f "$lib" ] || cp -L /usr/lib/libwebkit2gtk-4.1.so.0 "$lib"
    grep -q /usr/lib/webkit2gtk-4.1 "$lib"
    sed -i "s|/usr/lib/webkit2gtk-4\.1|././/lib/webkit2gtk-4.1|g" "$lib"
    [ -z "$OWNER" ] || chown -R "$OWNER" /out
'

cp -a "$WORK/extra/lib/." "$APPDIR/usr/lib/"
cp -a "$WORK/extra/bin/." "$APPDIR/usr/bin/"
# 7zip ships 7z as a front end that dlopens 7z.so from its own directory, both now in usr/bin.

# Wrap the manager (AppRun and shell integration both exec it by path) so it runs from $APPDIR/usr.
mv "$APPDIR/usr/bin/wsml-manager" "$APPDIR/usr/bin/wsml-manager.real"
cat > "$APPDIR/usr/bin/wsml-manager" <<'EOF'
#!/usr/bin/env bash
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}$here/../lib"
cd "$here/.."   # WebKit's patched helper path ././/lib/webkit2gtk-4.1 is relative to usr/
exec "$here/wsml-manager.real" "$@"
EOF
chmod +x "$APPDIR/usr/bin/wsml-manager"

# Self-check: every bundled ELF must resolve on this host with the bundle's libraries.
unresolved="$(find "$APPDIR/usr/bin" "$APPDIR/usr/lib/webkit2gtk-4.1" "$APPDIR/usr/share/wsml/reims-ctl/qemu/current/bin" -type f -exec sh -c 'head -c4 "$1" | grep -q ELF && LD_LIBRARY_PATH="$2" ldd "$1" | grep "not found" | sed "s|^|$1: |"' _ {} "$APPDIR/usr/lib" \;)"
[[ -z "$unresolved" ]] || { echo "[repack] ERROR: unresolved libraries:" >&2; echo "$unresolved" >&2; exit 1; }

echo "[repack] Bundled:"; ls "$WORK/extra/lib" "$WORK/extra/bin" | sed 's/^/  /'
chmod -R a+rX "$APPDIR"
rm -f "$OUT"
ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL" --no-appstream "$APPDIR" "$OUT"
chmod +x "$OUT"
ls -lh "$OUT"
