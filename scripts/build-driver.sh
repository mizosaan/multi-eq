#!/bin/bash
#
# build-driver.sh — MultiEQ 仮想ループバックドライバ（HAL plug-in）をビルドする。
#
# 出力: dist/MultiEQDriver.driver（arm64 + x86_64 のユニバーサルバイナリ）
#
# 使い方:
#   scripts/build-driver.sh                # 既定（Info.plist の MultiEQDeviceCount=2）でビルド
#   scripts/build-driver.sh --count 4      # バンドル内の MultiEQDeviceCount を 4 にしてビルド
#   scripts/build-driver.sh --test         # ビルド後にテストハーネスを実行する
#
# 署名:
#   環境変数 SIGN_IDENTITY があればそれを使う。無ければキーチェーン内の最初の
#   "Developer ID Application" を使い、それも無ければアドホック署名（-）にする。
#   台数は Info.plist に入っており、Info.plist は署名で封印されるので、
#   台数を変えたら必ず再署名が必要（install-driver.sh も再署名する）。
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC_DIR="$REPO_DIR/Driver"
DIST_DIR="$REPO_DIR/dist"
BUNDLE="$DIST_DIR/MultiEQDriver.driver"
BUILD_DIR="$REPO_DIR/.build/driver"
PLISTBUDDY=/usr/libexec/PlistBuddy

COUNT=""
RUN_TEST=0

usage() {
    sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --count)
            [ $# -ge 2 ] || { echo "エラー: --count には 1〜16 の整数を指定してください。" >&2; exit 1; }
            COUNT="$2"; shift 2 ;;
        --count=*)
            COUNT="${1#--count=}"; shift ;;
        --test)
            RUN_TEST=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "エラー: 不明なオプション: $1" >&2; usage >&2; exit 1 ;;
    esac
done

if [ -n "$COUNT" ]; then
    if ! [[ "$COUNT" =~ ^[0-9]+$ ]] || [ "$COUNT" -lt 1 ] || [ "$COUNT" -gt 16 ]; then
        echo "エラー: --count は 1〜16 の整数で指定してください（指定値: ${COUNT}）。" >&2
        exit 1
    fi
fi

SDK="$(xcrun --sdk macosx --show-sdk-path)"
# -Wfunction-effects: IO 経路（CA_REALTIME_API = nonblocking）からブロックし得る
# 関数を呼んでいないかをコンパイラに検査させる。
CFLAGS=(-std=c17 -O2 -g -Wall -Wextra -Werror -Wfunction-effects -fvisibility=hidden
        -isysroot "$SDK" -mmacosx-version-min=13.0)
LDFLAGS=(-bundle -framework CoreAudio -framework CoreFoundation)
SOURCES=("$SRC_DIR/MultiEQDriver.c" "$SRC_DIR/MultiEQProperties.c")

mkdir -p "$BUILD_DIR"
echo "==> ドライバをビルドしています (arm64, x86_64)"
for ARCH in arm64 x86_64; do
    clang "${CFLAGS[@]}" -arch "$ARCH" "${LDFLAGS[@]}" "${SOURCES[@]}" -o "$BUILD_DIR/MultiEQDriver-$ARCH"
done

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
lipo -create "$BUILD_DIR/MultiEQDriver-arm64" "$BUILD_DIR/MultiEQDriver-x86_64" \
     -output "$BUNDLE/Contents/MacOS/MultiEQDriver"
cp "$SRC_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"

if [ -n "$COUNT" ]; then
    "$PLISTBUDDY" -c "Set :MultiEQDeviceCount $COUNT" "$BUNDLE/Contents/Info.plist"
fi
plutil -lint -s "$BUNDLE/Contents/Info.plist"

# 署名に使う ID を決める（SIGN_IDENTITY → Developer ID Application → アドホック）。
resolve_identity() {
    if [ -n "${SIGN_IDENTITY:-}" ]; then
        echo "$SIGN_IDENTITY"; return
    fi
    local id
    id="$(security find-identity -v -p codesigning 2>/dev/null \
          | awk -F'"' '/Developer ID Application/ { print $2; exit }')"
    if [ -n "$id" ]; then
        echo "$id"
    else
        echo "-"
    fi
}
IDENTITY="$(resolve_identity)"
echo "==> 署名しています (identity: $IDENTITY)"
# 公証（notarization）には Apple のタイムスタンプ付き署名が必要。配布ビルドでは SIGN_TIMESTAMP=--timestamp を渡す
codesign --force --options runtime "${SIGN_TIMESTAMP:---timestamp=none}" --sign "$IDENTITY" "$BUNDLE"

echo "==> 完成: $BUNDLE"
lipo -info "$BUNDLE/Contents/MacOS/MultiEQDriver"
echo "    MultiEQDeviceCount = $("$PLISTBUDDY" -c 'Print :MultiEQDeviceCount' "$BUNDLE/Contents/Info.plist")"

if [ "$RUN_TEST" -eq 1 ]; then
    echo "==> テストハーネスをビルドしています"
    clang -std=c17 -O1 -g -Wall -Wextra -Werror -isysroot "$SDK" -mmacosx-version-min=13.0 \
          -framework CoreAudio -framework CoreFoundation \
          "$SRC_DIR/tests/MultiEQDriverTest.c" -o "$BUILD_DIR/MultiEQDriverTest"
    PLIST_COUNT="$("$PLISTBUDDY" -c 'Print :MultiEQDeviceCount' "$BUNDLE/Contents/Info.plist")"

    # 1) CFBundle 経由: ドライバは Info.plist の値を読むはず（coreaudiod と同じ経路）。
    echo "==> テスト 1/4: CFBundle 経由（Info.plist の台数 = $PLIST_COUNT を期待）"
    "$BUILD_DIR/MultiEQDriverTest" "$BUNDLE" "$PLIST_COUNT" cfbundle
    # 2) バンドル内の実行ファイルを dlopen: CoreFoundation が所属バンドルを辿れるので
    #    環境変数を与えても Info.plist の値が優先されるはず。
    echo "==> テスト 2/4: バンドル内実行ファイルを dlopen（環境変数より Info.plist = $PLIST_COUNT が優先）"
    MULTIEQ_DRIVER_DEVICE_COUNT=1 "$BUILD_DIR/MultiEQDriverTest" "$BUNDLE" "$PLIST_COUNT" dlopen
    # 3) バンドル外にコピーした実行ファイルを dlopen: 識別子で引けないので環境変数を使う。
    # 署名済みバンドルの実行ファイルは Info.plist を封印しているので単体では読み込めない。
    # リンカがアドホック署名した未加工のスライスから作り直す。
    lipo -create "$BUILD_DIR/MultiEQDriver-arm64" "$BUILD_DIR/MultiEQDriver-x86_64" -output "$BUILD_DIR/MultiEQDriver-standalone"
    echo "==> テスト 3/4: 単体実行ファイル + MULTIEQ_DRIVER_DEVICE_COUNT=3（3 台を期待）"
    MULTIEQ_DRIVER_DEVICE_COUNT=3 "$BUILD_DIR/MultiEQDriverTest" "$BUILD_DIR/MultiEQDriver-standalone" 3 dlopen
    # 4) 単体実行ファイルで環境変数も無い場合は既定の 2 台。
    echo "==> テスト 4/4: 単体実行ファイル・環境変数なし（既定の 2 台を期待）"
    env -u MULTIEQ_DRIVER_DEVICE_COUNT "$BUILD_DIR/MultiEQDriverTest" "$BUILD_DIR/MultiEQDriver-standalone" 2 dlopen
    echo "==> テストはすべて成功しました"
fi
