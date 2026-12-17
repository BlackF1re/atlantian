#!/usr/bin/env bash
# Release-upgrade gate: install the newly built AtlANTian packages into the
# newest eligible published SD release with the same transactional boot ABI,
# then verify persistent state survives. Prefer the private verified artifact;
# fall back to the signed public image if retention removed it.
set -euo pipefail

ARTIFACT_DIR=${1:?artifact directory}
PROJECT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$PROJECT/config/release.env"
TARGET_VERSION=${ATLANTIAN_VERSION:?}
TARGET_PACKAGE_VERSION=${ATLANTIAN_DEB_VERSION:?}
TARGET_MAJOR=${DEBIAN_MAJOR:?}
TARGET_BOOT_ABI=${ATLANTIAN_SD_BOOT_ABI:?}
REPO=${ATLANTIAN_RELEASE_UPGRADE_REPO:-${GITHUB_REPOSITORY:-BlackF1re/atlantian}}
API=${ATLANTIAN_RELEASE_UPGRADE_API:-https://api.github.com}
EXPAND_MIB=${ATLANTIAN_RELEASE_UPGRADE_EXPAND_MIB:-2048}

if [[ ${EUID} -ne 0 ]]; then
  exec sudo -E bash "$0" "$@"
fi

fail() { printf 'release upgrade: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "required command is missing: $1"; }
for cmd in curl gh git sed python3 jq dpkg dpkg-deb sha256sum losetup mount umount mountpoint parted e2fsck resize2fs chroot cmp awk truncate update-binfmts xz; do
  need "$cmd"
done
[[ $TARGET_MAJOR =~ ^[0-9]+$ ]] || fail 'target Debian major is not numeric'
[[ $TARGET_BOOT_ABI =~ ^[1-9][0-9]*$ ]] || fail 'target SD boot ABI is invalid'
[[ $EXPAND_MIB =~ ^[0-9]+$ ]] && (( EXPAND_MIB >= 1024 )) || fail 'ATLANTIAN_RELEASE_UPGRADE_EXPAND_MIB must be at least 1024'

canonical_version() {
  [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]]
}
ordering_version() {
  local value=$1 core prerelease
  if [[ $value =~ ^([0-9]+\.[0-9]+\.[0-9]+)-(.+)$ ]]; then
    core=${BASH_REMATCH[1]}
    prerelease=${BASH_REMATCH[2]}
    printf '%s~%s\n' "$core" "$prerelease"
  else
    printf '%s\n' "$value"
  fi
}
version_lt() { dpkg --compare-versions "$(ordering_version "$1")" lt "$(ordering_version "$2")"; }

source_boot_abi() {
  local source_sha=$1
  # A source without this declaration predates transactional A/B SD boot and is
  # discarded before any large Actions artifact is looked up or downloaded.
  git show "${source_sha}:config/release.env" 2>/dev/null \
    | sed -n 's/^ATLANTIAN_SD_BOOT_ABI=\([1-9][0-9]*\)$/\1/p' \
    | head -n1
}

platform=$(find "$ARTIFACT_DIR" -maxdepth 1 -name 'atlantian-platform_*.deb' -type f -print -quit)
kernel=$(find "$ARTIFACT_DIR" -maxdepth 1 -name 'atlantian-kernel_*.deb' -type f -print -quit)
release=$(find "$ARTIFACT_DIR" -maxdepth 1 -name 'atlantian-release_*.deb' -type f -print -quit)
[[ -s $platform && -s $kernel && -s $release ]] || fail 'target package set is incomplete'
for pkg in "$platform" "$kernel" "$release"; do
  [[ $(dpkg-deb -f "$pkg" Version) == "$TARGET_PACKAGE_VERSION" ]] || fail "wrong target package version: $pkg"
done

WORK=$(mktemp -d)
ROOTFS=$WORK/rootfs
LOOP=
cleanup() {
  set +e
  for path in "$ROOTFS/dev/pts" "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/boot" "$ROOTFS"; do
    mountpoint -q "$path" && umount -l "$path"
  done
  [[ -n ${LOOP:-} ]] && losetup -d "$LOOP" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$ROOTFS" "$WORK/source"

api_headers=(-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')
if [[ -n ${GH_TOKEN:-${GITHUB_TOKEN:-}} ]]; then
  api_headers+=(-H "Authorization: Bearer ${GH_TOKEN:-${GITHUB_TOKEN}}")
fi
curl -fsSL --retry 3 --connect-timeout 20 "${api_headers[@]}" \
  "$API/repos/$REPO/releases?per_page=100" -o "$WORK/releases.json"

SOURCE_TAG=
SOURCE_VERSION=
SOURCE_SHA=
SOURCE_RUN_ID=
SOURCE_ARTIFACT_NAME=
while IFS= read -r tag; do
  [[ $tag == v* ]] || continue
  version=${tag#v}
  canonical_version "$version" || continue
  version_lt "$version" "$TARGET_VERSION" || continue
  source_major=${version%%.*}
  (( source_major == TARGET_MAJOR || source_major == TARGET_MAJOR - 1 )) || continue
  if [[ -n $SOURCE_VERSION ]] && ! version_lt "$SOURCE_VERSION" "$version"; then
    continue
  fi

  source_sha=$(gh api "repos/$REPO/commits/$tag" --jq .sha 2>/dev/null || true)
  [[ $source_sha =~ ^[0-9a-f]{40}$ ]] || continue
  [[ $(source_boot_abi "$source_sha") == "$TARGET_BOOT_ABI" ]] || continue

  artifact_name="atlantian-verified-${source_sha}"
  run_id=$(
    SOURCE_SHA_CANDIDATE="$source_sha" gh api --method GET "repos/$REPO/actions/artifacts" \
      -f name="$artifact_name" \
      -f per_page=100 \
      --jq '[.artifacts[] | select(.expired == false and .workflow_run.head_sha == env.SOURCE_SHA_CANDIDATE)] | sort_by(.created_at) | last | .workflow_run.id // empty' \
      2>/dev/null || true
  )
  [[ $run_id =~ ^[0-9]+$ ]] || run_id=

  SOURCE_TAG=$tag
  SOURCE_VERSION=$version
  SOURCE_SHA=$source_sha
  SOURCE_RUN_ID=$run_id
  SOURCE_ARTIFACT_NAME=$artifact_name
done < <(jq -r '.[] | select(.draft == false) | .tag_name // empty' "$WORK/releases.json")

if [[ -z $SOURCE_TAG ]]; then
  echo "No earlier eligible published SD release with boot ABI $TARGET_BOOT_ABI; release-upgrade gate is not applicable."
  exit 0
fi

echo "SD release upgrade gate (boot ABI $TARGET_BOOT_ABI): $SOURCE_TAG -> v$TARGET_VERSION"
METADATA=$WORK/source/RELEASE-METADATA.json
SUMS=$WORK/source/SHA256SUMS
if [[ -n $SOURCE_RUN_ID ]]; then
  gh run download "$SOURCE_RUN_ID" \
    --repo "$REPO" \
    --name "$SOURCE_ARTIFACT_NAME" \
    --dir "$WORK/source"
  [[ -s $WORK/source/VERIFIED-SOURCE-SHA ]] || fail 'source verified artifact has no source-SHA seal'
  [[ -s $WORK/source/VERIFIED-VERSION ]] || fail 'source verified artifact has no version seal'
  [[ $(cat "$WORK/source/VERIFIED-SOURCE-SHA") == "$SOURCE_SHA" ]] || fail 'source verified artifact SHA mismatch'
  [[ $(cat "$WORK/source/VERIFIED-VERSION") == "$SOURCE_VERSION" ]] || fail 'source verified artifact version mismatch'
  source_kind="verified Actions artifact $SOURCE_ARTIFACT_NAME"
else
  echo 'Private source artifact unavailable; verifying the signed public release image.'
  . "$PROJECT/config/release-trust.env"
  compressed="atlantian-$SOURCE_VERSION.img.xz"
  gh release download "$SOURCE_TAG" --repo "$REPO" --dir "$WORK/source" \
    --pattern "$compressed" --pattern RELEASE-METADATA.json \
    --pattern SHA256SUMS --pattern SHA256SUMS.sigstore.json
  curl -fL --retry 3 --connect-timeout 20 -o "$WORK/cosign" "$ATLANTIAN_COSIGN_AMD64_URL"
  [[ $(sha256sum "$WORK/cosign" | awk '{print $1}') == "$ATLANTIAN_COSIGN_AMD64_SHA256" ]] || fail 'Cosign checksum mismatch'
  chmod 0755 "$WORK/cosign"
  "$WORK/cosign" verify-blob "$SUMS" --bundle "$WORK/source/SHA256SUMS.sigstore.json" \
    --certificate-identity "$ATLANTIAN_RELEASE_SIGNING_IDENTITY" \
    --certificate-oidc-issuer "$ATLANTIAN_RELEASE_SIGNING_ISSUER"
  for name in "$compressed" RELEASE-METADATA.json; do
    expected=$(awk -v name="$name" '$2 == name || $2 == "*" name { print $1; exit }' "$SUMS")
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "signed manifest lacks digest for $name"
    [[ $(sha256sum "$WORK/source/$name" | awk '{print $1}') == "$expected" ]] || fail "signed asset checksum mismatch: $name"
  done
  revision=$(jq -er .source_revision "$METADATA")
  [[ $revision =~ ^[0-9a-f]{12,40}$ && $SOURCE_SHA == "$revision"* ]] || fail 'signed source revision mismatch'
  xz -dc "$WORK/source/$compressed" >"$WORK/source/${compressed%.xz}"
  source_kind="signed public release image"
fi
[[ -s $METADATA && -s $SUMS ]] || fail 'source metadata/checksums are incomplete'

image_name=$(python3 - "$METADATA" "$SOURCE_VERSION" <<'PY'
import json, os, sys
path, version = sys.argv[1:]
with open(path, encoding='utf-8') as f:
    m = json.load(f)
assert m['schema_version'] == 1
assert m['release'] == version
image = m['image']
assert image == os.path.basename(image) and image.endswith('.img')
print(image)
PY
)
IMAGE=$WORK/source/$image_name
[[ -s $IMAGE ]] || fail "source verified artifact is missing image: $image_name"
if [[ -n $SOURCE_RUN_ID ]]; then
  expected=$(awk -v name="$image_name" '$2 == name || $2 == "*" name { print $1; exit }' "$SUMS")
  [[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "SHA256SUMS has no digest for $image_name"
  actual=$(sha256sum "$IMAGE" | awk '{print $1}')
  [[ $actual == "$expected" ]] || fail "source release image checksum mismatch: expected $expected, got $actual"
else
  [[ "$image_name.xz" == "$compressed" ]] || fail 'signed image name mismatch'
fi

truncate -s "+${EXPAND_MIB}M" "$IMAGE"
parted -s "$IMAGE" resizepart 2 100%
LOOP=$(losetup --find --show --partscan "$IMAGE")
udevadm settle 2>/dev/null || true
[[ -b ${LOOP}p1 && -b ${LOOP}p2 ]] || fail "partition devices were not created for $LOOP"
set +e
e2fsck -fy "${LOOP}p2" >/dev/null
e2fsck_rc=$?
set -e
(( e2fsck_rc <= 1 )) || fail "e2fsck failed for source release rootfs (exit $e2fsck_rc)"
resize2fs "${LOOP}p2" >/dev/null
mount "${LOOP}p2" "$ROOTFS"
mkdir -p "$ROOTFS/boot"
mount "${LOOP}p1" "$ROOTFS/boot"

SOURCE_INSTALLED=$(cat "$ROOTFS/usr/lib/atlantian/version" 2>/dev/null || true)
[[ $SOURCE_INSTALLED == "$SOURCE_VERSION" ]] || fail "release/image version mismatch: tag $SOURCE_VERSION, image $SOURCE_INSTALLED"
SOURCE_MAJOR=${SOURCE_INSTALLED%%.*}
[[ $SOURCE_MAJOR =~ ^[0-9]+$ ]] || fail 'source image has invalid Debian-major marker'
SOURCE_BOOT_ABI=$(cat "$ROOTFS/boot/atlantian-boot-abi" 2>/dev/null || true)
[[ $SOURCE_BOOT_ABI == "$TARGET_BOOT_ABI" ]] || fail "source image boot ABI mismatch: source tree declares $TARGET_BOOT_ABI, image contains ${SOURCE_BOOT_ABI:-none}"
[[ -s "$ROOTFS/boot/atlantian-A.itb" && -s "$ROOTFS/boot/atlantian-B.itb" ]] || fail 'source image declares the current SD boot ABI but does not contain both A/B FIT slots'

printf 'upgrade-persistence-sentinel\n' >"$ROOTFS/etc/atlantian-upgrade-test.conf"
printf '0123456789abcdef0123456789abcdef\n' >"$ROOTFS/etc/machine-id"
mkdir -p "$ROOTFS/etc/ssh"
printf 'upgrade-host-key-sentinel\n' >"$ROOTFS/etc/ssh/ssh_host_ed25519_key"
chmod 0600 "$ROOTFS/etc/ssh/ssh_host_ed25519_key"
cp "$ROOTFS/etc/machine-id" "$WORK/machine-id.before"
cp "$ROOTFS/etc/ssh/ssh_host_ed25519_key" "$WORK/host-key.before"
cp "$ROOTFS/etc/atlantian-upgrade-test.conf" "$WORK/persistent.before"
cp "$ROOTFS/boot/BOOT.bin" "$WORK/BOOT.bin.before"

if [[ -x /usr/bin/qemu-arm-static ]]; then
  install -m 0755 /usr/bin/qemu-arm-static "$ROOTFS/usr/bin/qemu-arm-static"
fi
for fs in dev proc sys; do mkdir -p "$ROOTFS/$fs"; done
mount --bind /dev "$ROOTFS/dev"
mkdir -p "$ROOTFS/dev/pts"
mount -t devpts devpts "$ROOTFS/dev/pts"
mount -t proc proc "$ROOTFS/proc"
mount -t sysfs sys "$ROOTFS/sys"
mkdir -p "$ROOTFS/tmp"
for pkg in "$platform" "$kernel" "$release"; do cp "$pkg" "$ROOTFS/tmp/$(basename "$pkg")"; done

if (( TARGET_MAJOR == SOURCE_MAJOR )); then
  chroot "$ROOTFS" /bin/bash -euxc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" install -y /tmp/atlantian-platform_*.deb /tmp/atlantian-kernel_*.deb /tmp/atlantian-release_*.deb
    dpkg --audit
  '
elif (( TARGET_MAJOR == SOURCE_MAJOR + 1 )); then
  install -d -m 0755 "$ROOTFS/run"
  printf '%s\n' "$TARGET_VERSION" >"$ROOTFS/run/atlantian-major-upgrade-authorized"
  chroot "$ROOTFS" /bin/bash -euxc '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" install -y /tmp/atlantian-platform_*.deb /tmp/atlantian-kernel_*.deb /tmp/atlantian-release_*.deb
    apt-get update
    apt-get -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" full-upgrade -y
    dpkg --audit
  '
  rm -f "$ROOTFS/run/atlantian-major-upgrade-authorized"
else
  fail "source release Debian major $SOURCE_MAJOR is not a supported predecessor of target $TARGET_MAJOR"
fi

[[ $(cat "$ROOTFS/usr/lib/atlantian/version") == "$TARGET_VERSION" ]] || fail 'target release identity was not installed'
[[ $(cat "$ROOTFS/usr/lib/atlantian/package-version") == "$TARGET_PACKAGE_VERSION" ]] || fail 'target package identity was not installed'
grep -qx 'ID=debian' "$ROOTFS/etc/os-release" || fail 'upgraded system no longer identifies as Debian'
grep -qx 'VARIANT_ID=atlantian' "$ROOTFS/etc/os-release" || fail 'upgraded system lost AtlANTian variant identity'
cmp -s "$WORK/machine-id.before" "$ROOTFS/etc/machine-id" || fail 'machine-id changed during package upgrade'
cmp -s "$WORK/host-key.before" "$ROOTFS/etc/ssh/ssh_host_ed25519_key" || fail 'SSH host key changed during package upgrade'
cmp -s "$WORK/persistent.before" "$ROOTFS/etc/atlantian-upgrade-test.conf" || fail 'persistent /etc state changed during package upgrade'
[[ -s "$ROOTFS/boot/BOOT.bin" && -s "$ROOTFS/boot/u-boot.img" && -s "$ROOTFS/boot/boot.scr" ]] || fail 'SD boot assets are missing after package upgrade'

new_conffiles=$(chroot "$ROOTFS" dpkg-query -W -f='${Conffiles}\n' atlantian-platform)
if grep -qE '^ /etc/systemd/system/atlantian-.*\.(service|timer)( |$)' <<<"$new_conffiles"; then
  fail 'atlantian-platform registers vendor systemd units as conffiles'
fi

echo "SD release upgrade gate passed: $SOURCE_TAG -> v$TARGET_VERSION ($source_kind)"
