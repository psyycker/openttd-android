#!/bin/bash
# Builds the OpenTTD Touch APK on the maintainer's home server and publishes it on GitHub.
# Called by .woodpecker/android.yaml on the host agent (Woodpecker "local" backend, runs as the server user, no container).
#
#   push to main            -> "nightly" build, replaces the `nightly` pre-release on GitHub (installs as the separate Nightly app)
#   tag vX.Y.Z (on stable)  -> release build, publishes the GitHub release vX.Y.Z (identifies as the OpenTTD release it is based on)
#   manual run              -> KIND=test (default): build only, nothing published; KIND=nightly on main to republish the nightly
#
# Env from Woodpecker: CI_PIPELINE_EVENT, CI_COMMIT_SHA, CI_COMMIT_BRANCH, CI_COMMIT_TAG
# Secrets: ANDROID_KEYSTORE_BASE64, ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS, ANDROID_KEY_PASSWORD
# Optional (manual runs set them as pipeline variables): KIND, DRY_PUBLISH=1 (print the gh commands instead of running them),
#   OVERWRITE=1 (replace the APK of an existing release), ALLOW_KEY_CHANGE=1 (publish although the signing key differs from the
#   newest release: installed copies must be uninstalled first)
set -euo pipefail

# The local backend gives each step a throwaway $HOME; everything this build needs (gh login, gradle and vcpkg caches, the JDK, the SDK) is in the real one.
HOME="$(getent passwd "$(id -un)" | cut -d: -f6)"; export HOME

FORK="psyycker/openttd-android"
VCPKG_COMMIT=65514b43a035548911e1789071785a9827470cdc   # the version vcpkg.json's baselines are part of
NDK_VERSION=29.0.14206865
BASE="$HOME/.cache/openttd-ci"; SRC="$BASE/src"; DIST="$BASE/dist"; WORK="$BASE/tmp"; RESULT="$BASE/last-result.txt"
mkdir -p "$DIST" "$WORK"; rm -f "$RESULT"

ANDROID_HOME="$HOME/.local/share/android-sdk-native"   # SDK from ~/Android/Sdk with the native arm64 NDK shim (Google's NDK is x86-64 only)
ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$NDK_VERSION"
export ANDROID_HOME ANDROID_SDK_ROOT="$ANDROID_HOME" ANDROID_NDK_HOME ANDROID_NDK_ROOT="$ANDROID_NDK_HOME"
export JAVA_HOME="${JAVA_HOME:-$HOME/jdk}" VCPKG_FORCE_SYSTEM_BINARIES=1 VCPKG_DISABLE_METRICS=1
export PATH="$JAVA_HOME/bin:$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/usr/bin:/bin"
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy GITHUB_TOKEN GH_TOKEN GITEA_TOKEN   # gh must use its stored login

say() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "FAILED: $*" >&2; exit 1; }
run() { if [ "${DRY_PUBLISH:-0}" = 1 ]; then echo "[dry run] $*"; else "$@"; fi; }

# ---- what is this run for?
EVENT="${CI_PIPELINE_EVENT:-manual}"; SHA="${CI_COMMIT_SHA:-}"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "no commit to build (CI_COMMIT_SHA is '$SHA')"
TAG=""
case "$EVENT" in
  tag)
    TAG="${CI_COMMIT_TAG:-}"
    [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "tag '$TAG' is not a release tag (vMAJOR.MINOR.PATCH)"
    KIND=release ;;
  push)
    [ "${CI_COMMIT_BRANCH:-}" = main ] || { say "push to '${CI_COMMIT_BRANCH:-?}': nothing to build"; exit 0; }
    KIND=nightly ;;
  manual)
    KIND="${KIND:-test}"
    case "$KIND" in
      test) ;;
      nightly) [ "${CI_COMMIT_BRANCH:-}" = main ] || die "a nightly is built from main only (this run is on '${CI_COMMIT_BRANCH:-?}')" ;;
      *) die "KIND must be test or nightly for a manual run (releases come from a v* tag on stable)" ;;
    esac ;;
  *) die "unsupported event '$EVENT'" ;;
esac
say "event=$EVENT kind=$KIND commit=${SHA:0:10}${TAG:+ tag=$TAG}"

for t in git gh zip unzip cmake ninja; do command -v "$t" >/dev/null || die "$t is not installed on the build host"; done
[ "$(git -C "$HOME/vcpkg" rev-parse HEAD)" = "$VCPKG_COMMIT" ] || die "~/vcpkg is not at the pinned commit $VCPKG_COMMIT"
[ -d "$ANDROID_NDK_HOME/toolchains" ] || die "the native NDK shim is missing at $ANDROID_NDK_HOME"
if [ "$KIND" != test ]; then gh api user --jq .login >/dev/null 2>&1 || die "gh is not logged in to GitHub on the build host"; fi

# ---- source: a persistent clone of the fork (the version code is the commit count, so it needs the whole history and the tags)
if [ ! -d "$SRC/.git" ]; then say "cloning $FORK (first run, a few minutes)"; git clone -q --no-checkout "https://github.com/$FORK.git" "$SRC"; fi
cd "$SRC"
git config user.name "woodpecker-ci"; git config user.email "ci@localhost"
git reset -q --hard 2>/dev/null || true
git fetch -q origin --force --prune --tags '+refs/heads/*:refs/remotes/origin/*'
git cat-file -e "$SHA^{commit}" 2>/dev/null || die "commit ${SHA:0:10} is not on GitHub (a force-push replaced it?)"
git checkout -q --detach "$SHA"
git clean -fdxq   # always from scratch: the nightly and release builds differ in app id and version, stale outputs would be wrong
git tag --points-at HEAD | xargs -r git tag -d >/dev/null   # OpenTTD takes its version from a tag on HEAD

if [ "$KIND" = release ]; then
  git merge-base --is-ancestor "$SHA" origin/stable || die "release tags must be on the stable branch"
  # Releases are OpenTTD releases with only the Android front-end added: identify as the OpenTTD release they are based on, so they can join its multiplayer servers.
  OPENTTD_VERSION="$(sed -nE 's/^ *VERSION ([0-9]+\.[0-9]+).*/\1/p' CMakeLists.txt | head -n 1)"
  [ -n "$OPENTTD_VERSION" ] || die "could not read the OpenTTD version from CMakeLists.txt"
  git tag -f "$OPENTTD_VERSION" HEAD >/dev/null
  VERSION="${TAG#v}"; ARTIFACT="OpenTTD-$VERSION-android-arm64.apk"
  say "the game will identify as OpenTTD $OPENTTD_VERSION"
elif [ "$KIND" = nightly ]; then
  VERSION="nightly-$(date -u +%Y%m%d)-${SHA:0:10}"; ARTIFACT="OpenTTD-$VERSION-android-arm64.apk"
else
  VERSION="test-${SHA:0:10}"; ARTIFACT="OpenTTD-$VERSION-android-arm64.apk"
fi

# ---- signing key
export OPENTTD_VERSION_NAME="$VERSION" OPENTTD_NIGHTLY=0; [ "$KIND" = nightly ] && export OPENTTD_NIGHTLY=1
if [ -n "${ANDROID_KEYSTORE_BASE64:-}" ]; then
  echo "$ANDROID_KEYSTORE_BASE64" | base64 -d > "$WORK/release.jks"; chmod 600 "$WORK/release.jks"
  export OPENTTD_KEYSTORE="$WORK/release.jks" OPENTTD_KEYSTORE_PASSWORD="$ANDROID_KEYSTORE_PASSWORD" OPENTTD_KEY_ALIAS="$ANDROID_KEY_ALIAS" OPENTTD_KEY_PASSWORD="$ANDROID_KEY_PASSWORD"
  SIGNED=release
else
  [ "$KIND" = test ] || die "published builds must be signed with the release key: the android_keystore_* secrets are missing in Woodpecker"
  say "no release key configured: this test APK is signed with a throwaway debug key"; SIGNED=debug
fi
trap 'rm -f "$WORK/release.jks"' EXIT

# ---- build
cat > os/android/local.properties <<EOF
sdk.dir=$ANDROID_HOME
cmake.dir=/usr
vcpkg.root=$HOME/vcpkg
EOF
say "gradle assembleRelease (compiles everything: expect several minutes)"
( cd os/android && ./gradlew assembleRelease --console=plain --no-daemon )
APK="os/android/app/build/outputs/apk/release/app-release.apk"; [ -s "$APK" ] || die "gradle finished but there is no APK"
OUT="$DIST/$ARTIFACT"; cp "$APK" "$OUT"; say "built $OUT ($(du -h "$OUT" | cut -f1))"
ls -t "$DIST"/*.apk 2>/dev/null | tail -n +6 | xargs -r rm -f   # keep the 5 newest

AS="$(ls -d "$ANDROID_HOME"/build-tools/*/ | sort -V | tail -1)apksigner"
cert() { "$AS" verify --print-certs "$1" 2>/dev/null | sed -n 's/^Signer #1 certificate SHA-256 digest: //p'; }
MYCERT="$(cert "$OUT")"; say "APK signer (SHA-256): ${MYCERT:-unknown} [$SIGNED key]"
{ echo "kind=$KIND"; echo "version=$VERSION"; echo "apk=$OUT"; echo "signer=$MYCERT"; echo "published=no"; } > "$RESULT"

# ---- publish on GitHub
if [ "$KIND" = release ]; then
  [ -n "$MYCERT" ] || die "could not read the APK's signing certificate; not publishing"
  gh api "repos/$FORK/git/ref/tags/$TAG" >/dev/null 2>&1 || die "tag $TAG is not on GitHub"
  if gh release view "$TAG" -R "$FORK" >/dev/null 2>&1; then
    HAS_APK=$(gh release view "$TAG" -R "$FORK" --json assets --jq '[.assets[].name|select(endswith(".apk"))]|length')
    [ "$HAS_APK" = 0 ] || [ "${OVERWRITE:-0}" = 1 ] || die "release $TAG already has an APK on GitHub; delete the release or set OVERWRITE=1 on a manual run"
  fi
  # Phones only accept an update signed by the same key: compare with the newest published release.
  PREV_TAG=$(gh release list -R "$FORK" --exclude-pre-releases --limit 5 --json tagName --jq '.[].tagName' | grep -v -x "$TAG" | head -1 || true)
  if [ -n "$PREV_TAG" ]; then
    rm -rf "$WORK/prev"; mkdir -p "$WORK/prev"
    if gh release download "$PREV_TAG" -R "$FORK" -p '*.apk' -D "$WORK/prev" >/dev/null 2>&1; then
      PREVCERT="$(cert "$(ls "$WORK"/prev/*.apk | head -1)")"
      if [ "$PREVCERT" = "$MYCERT" ]; then say "signing key matches the one used for $PREV_TAG"
      elif [ "${ALLOW_KEY_CHANGE:-0}" = 1 ]; then say "WARNING: signing key changed since $PREV_TAG ($PREVCERT -> $MYCERT)"
      else die "this APK is signed with a different key than $PREV_TAG: installed copies could not update. Not publishing (ALLOW_KEY_CHANGE=1 overrides)."; fi
    fi
  fi
  if gh release view "$TAG" -R "$FORK" >/dev/null 2>&1; then run gh release upload "$TAG" "$OUT" -R "$FORK" --clobber
  else run gh release create "$TAG" "$OUT" -R "$FORK" --title "$TAG" --generate-notes --verify-tag; fi
  say "published release $TAG${DRY_PUBLISH:+ (dry run: nothing was sent)}"; sed -i 's/^published=no/published=yes/' "$RESULT"; echo "url=https://github.com/$FORK/releases/tag/$TAG" >> "$RESULT"

elif [ "$KIND" = nightly ]; then
  [ -n "$MYCERT" ] || die "could not read the APK's signing certificate; not publishing"
  # Replace the previous nightly (release and tag) with one built from this commit; --target creates the tag on GitHub itself.
  run gh release delete nightly -R "$FORK" --cleanup-tag --yes 2>/dev/null || true
  run gh release create nightly "$OUT" -R "$FORK" --target "$SHA" --prerelease --latest=false --title "Nightly build" \
    --notes "Automatic build of the main branch (OpenTTD's newest beta/RC, or the latest release when there is none), $VERSION. Installs as a separate \"OpenTTD Touch Nightly\" app; it can only play multiplayer with identical builds."
  say "published the nightly${DRY_PUBLISH:+ (dry run: nothing was sent)}"; sed -i 's/^published=no/published=yes/' "$RESULT"; echo "url=https://github.com/$FORK/releases/tag/nightly" >> "$RESULT"
fi
[ "${DRY_PUBLISH:-0}" = 1 ] && sed -i 's/^published=.*/published=dry-run/' "$RESULT"
say "done"
