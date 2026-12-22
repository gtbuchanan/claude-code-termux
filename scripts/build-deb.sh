#!/data/data/com.termux/files/usr/bin/bash
#
# Assemble the claude-code-termux .deb. Runs inside termux/termux-docker:aarch64
# alongside build-wrapper.sh (it stages the wrapper that build-wrapper.sh
# compiles with Termux's clang), hence the absolute Termux shebang.
#
#   ./build-deb.sh [version]     # defaults to scripts/version.sh (CalVer)
#
# The package version is the INSTALLER version, not the Claude Code version —
# Claude's version is resolved on-device at run time (latest, or pinned via
# /etc/claude-code-termux.conf or $CLAUDE_CODE_VERSION).
#
# The .deb is hand-assembled with `dpkg-deb --build` rather than debhelper:
# debhelper isn't available on Termux and would force a split build for a
# package that's just shell + one ~20-line C file. This is a GitHub-released
# bridge .deb, never destined for the Debian archive.
#
set -euo pipefail

# Termux defaults to umask 077, which would make the DEBIAN control directory
# 0700 and the redirected control/conffiles 0600 — dpkg-deb rejects a control
# directory outside 0755..0775 ("bad permissions"). Normalize to 022 so every
# mkdir/install -d and `>`-redirected file below is group/other-readable
# regardless of the caller's umask. (`install -m` modes are already explicit.)
umask 022

VERSION="${1:-$(bash "$(dirname "$0")/version.sh")}"
ARCH=aarch64
PKG=claude-code-termux
PREFIX_REL=data/data/com.termux/files/usr

root=$(cd "$(dirname "$0")/.." && pwd)
build="$root/artifacts/build"
pkgdir="$root/artifacts/packages"
stage="$build/${PKG}_${VERSION}_${ARCH}"

# The compiled launcher wrapper + uname shim must be built first
# (build-wrapper.sh, inside termux/termux-docker:aarch64) so the ELF matches the
# device.
[ -x "$build/claude" ] || {
  echo "error: $build/claude not found — run build-wrapper.sh first." >&2
  exit 1
}
[ -f "$build/uname-spoof.so" ] || {
  echo "error: $build/uname-spoof.so not found — run build-wrapper.sh first." >&2
  exit 1
}
[ -f "$build/resolv-redirect.so" ] || {
  echo "error: $build/resolv-redirect.so not found — run build-wrapper.sh first." >&2
  exit 1
}
[ -f "$build/execpath-redirect.so" ] || {
  echo "error: $build/execpath-redirect.so not found — run build-wrapper.sh first." >&2
  exit 1
}
[ -f "$build/launcher-redirect.so" ] || {
  echo "error: $build/launcher-redirect.so not found — run build-wrapper.sh first." >&2
  exit 1
}

# Reset only the staging tree, preserving the compiled wrapper at $build/claude.
rm -rf "$stage"
mkdir -p "$stage/DEBIAN" "$pkgdir"

# Control metadata + maintainer scripts.
sed "s/@VERSION@/$VERSION/" "$root/package/control" >"$stage/DEBIAN/control"
install -m 0755 "$root/package/postinst" "$stage/DEBIAN/postinst"
install -m 0755 "$root/package/prerm" "$stage/DEBIAN/prerm"
install -m 0755 "$root/package/postrm" "$stage/DEBIAN/postrm"
printf '/%s/etc/%s.conf\n' "$PREFIX_REL" "$PKG" >"$stage/DEBIAN/conffiles"

# Payload, staged under the Termux prefix.
install -d "$stage/$PREFIX_REL/bin"
install -d "$stage/$PREFIX_REL/lib/$PKG"
install -d "$stage/$PREFIX_REL/libexec/$PKG"
install -d "$stage/$PREFIX_REL/etc"
# Drop-ins go here. The package ships the directory and no file in it, so dpkg
# never prompts about one on upgrade.
install -d "$stage/$PREFIX_REL/etc/$PKG.conf.d"
install -d "$stage/$PREFIX_REL/share/doc/$PKG"
install -m 0755 "$build/claude" "$stage/$PREFIX_REL/bin/claude"
# The wrapper LD_PRELOADs these; the paths baked into it must match.
install -m 0644 "$build/uname-spoof.so" "$stage/$PREFIX_REL/lib/$PKG/uname-spoof.so"
install -m 0644 "$build/resolv-redirect.so" "$stage/$PREFIX_REL/lib/$PKG/resolv-redirect.so"
install -m 0644 "$build/execpath-redirect.so" "$stage/$PREFIX_REL/lib/$PKG/execpath-redirect.so"
# postinst preloads this one into Claude's subprocesses; the path it writes
# into settings.json must match.
install -m 0644 "$build/launcher-redirect.so" "$stage/$PREFIX_REL/lib/$PKG/launcher-redirect.so"
install -m 0755 "$root/package/payload/bin/claude-code-termux-update" "$stage/$PREFIX_REL/bin/claude-code-termux-update"
# dsc discovers resource manifests on PATH, so this one sits beside the command
# it runs.
sed "s/@VERSION@/$VERSION/" "$root/package/payload/bin/claude-code-termux.dsc.resource.json" \
  >"$stage/$PREFIX_REL/bin/claude-code-termux.dsc.resource.json"
install -m 0755 "$root/package/payload/libexec/bootstrap.sh" "$stage/$PREFIX_REL/libexec/$PKG/bootstrap.sh"
install -m 0755 "$root/package/payload/libexec/link-native.sh" "$stage/$PREFIX_REL/libexec/$PKG/link-native.sh"
install -m 0644 "$root/package/payload/libexec/config.sh" "$stage/$PREFIX_REL/libexec/$PKG/config.sh"
install -m 0644 "$root/package/payload/etc/claude-code-termux.conf" "$stage/$PREFIX_REL/etc/$PKG.conf"
install -m 0644 "$root/README.md" "$stage/$PREFIX_REL/share/doc/$PKG/README.md"

out="$pkgdir/${PKG}_${VERSION}_${ARCH}.deb"
dpkg-deb --build --root-owner-group "$stage" "$out"
echo "$out"
