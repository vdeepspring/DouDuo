#!/bin/bash
# 本机编译的唯一入口：固定用 build/ 下的目录，一次只编一个，后来的自动排队。
# 不要直接敲 xcodebuild 另建编译目录，也不要整份复制代码或 Vendor（一套就是 1～2.6GB）。
#
#   scripts/build.sh sim [udid]            模拟器 Debug；给了 udid 就编完装进去（和编译在同一把锁里）
#   scripts/build.sh sim-release [udid]    模拟器 Release，量性能用
#   scripts/build.sh test <scheme> <udid> [xcodebuild 参数…]
#   scripts/build.sh ipa <输出目录> [提交]  从干净的提交（默认 HEAD）编真机包并打未签名 IPA
#
# 编译日志：build/logs/<模式>.log（每次覆盖）。排队最多等 60 分钟，用 DOUDUO_BUILD_WAIT=秒数 改。
set -euo pipefail
usage() { sed -n '5,8p' "$0" | sed 's/^# *//' >&2; exit 64; }

# 工作树里也用主仓库的 build/，不各建一套
common=$(cd "$(dirname "$0")" && git rev-parse --path-format=absolute --git-common-dir)
MAIN=$(dirname "$common")
SRC=$(cd "$(dirname "$0")/.." && pwd -P)
OUT="$MAIN/build"
mode=${1:-}
case "$mode" in sim|sim-release|test|ipa) ;; *) usage ;; esac

if [ -z "${DOUDUO_BUILD_LOCKED:-}" ]; then
  mkdir -p "$OUT/logs"
  export DOUDUO_BUILD_LOCKED=1
  lockf -k -s -t 0 "$OUT/.build.lock" true || echo "有别的编译在跑，排队等它结束…" >&2
  rc=0
  lockf -k -t "${DOUDUO_BUILD_WAIT:-3600}" "$OUT/.build.lock" "$SRC/scripts/build.sh" "$@" || rc=$?
  [ "$rc" -ne 75 ] || echo "❌ 等太久了，前一个编译还没结束" >&2
  exit "$rc"
fi
shift
LOG="$OUT/logs/$mode.log"

sh "$MAIN/scripts/fetch-vlckit.sh" >&2
[ -d "$MAIN/Vendor/OpenDy/DDOpenDy.xcframework" ] || "$MAIN/scripts/build-opendy.sh"

# 二进制组件只留主仓库一份，别处用链接
link_vendor() {
  [ "$1" != "$MAIN" ] || return 0
  local p
  for p in Vendor/VLCKit/VLCKit-all.xcframework Vendor/OpenDy/DDOpenDy.xcframework; do
    [ -e "$1/$p" ] || ln -s "$MAIN/$p" "$1/$p"
  done
}

run() {  # run <源码目录> <xcodebuild 参数…>
  local src=$1; shift
  if ! (cd "$src" && xcodebuild -project DouDuo.xcodeproj "$@") > "$LOG" 2>&1; then
    grep -E 'error:|TEST FAILED|BUILD FAILED' "$LOG" | sort -u | head -20 >&2 || true
    echo "❌ 失败，完整日志：$LOG" >&2; exit 1
  fi
}

case "$mode" in
  sim|sim-release)
    config=Debug; [ "$mode" = sim ] || config=Release
    link_vendor "$SRC"
    run "$SRC" -scheme DouDuo -configuration "$config" -destination 'generic/platform=iOS Simulator' \
      -derivedDataPath "$OUT/dd" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build
    app="$OUT/dd/Build/Products/$config-iphonesimulator/DouDuo.app"
    [ -z "${1:-}" ] || xcrun simctl install "$1" "$app"
    echo "✅ $app" ;;
  test)
    [ $# -ge 2 ] || usage
    scheme=$1 udid=$2; shift 2
    link_vendor "$SRC"
    run "$SRC" -scheme "$scheme" -destination "id=$udid" -derivedDataPath "$OUT/dd" \
      CODE_SIGNING_ALLOWED=NO "$@" test
    grep -E 'Executed [0-9]+ test' "$LOG" | tail -1 ;;
  ipa)
    [ $# -ge 1 ] || usage
    mkdir -p "$1"; dest=$(cd "$1" && pwd -P)
    sha=$(git -C "$SRC" rev-parse --verify "${2:-HEAD}^{commit}")
    clean="$OUT/clean-src"
    [ -d "$clean/.git" ] || git clone -q --local --no-checkout "$MAIN" "$clean"
    git -C "$clean" fetch -q origin "$sha"
    git -C "$clean" checkout -q --force --detach "$sha"
    git -C "$clean" clean -fdq
    link_vendor "$clean"
    run "$clean" -scheme DouDuo -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
      -derivedDataPath "$OUT/dd-ipa" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY= CODE_SIGN_ENTITLEMENTS= build
    stage="$OUT/ipa-stage"; mkdir -p "$stage"
    ditto "$OUT/dd-ipa/Build/Products/Release-iphoneos/DouDuo.app" "$stage/$sha/DouDuo.app"
    xcrun strip "$stage/$sha/DouDuo.app/DouDuo"
    rc=0; python3 "$clean/scripts/package_unsigned.py" "$stage/$sha/DouDuo.app" "$dest" || rc=$?
    rm -rf "${stage:?}/$sha"
    exit "$rc" ;;
esac
