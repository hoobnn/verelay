#!/bin/bash
# 重新生成 Vendor/WebRTCAPM.xcframework（WebRTC AEC3 的 arm64 静态库）。
# 平时构建 App 不需要运行；升级 WebRTC 或改动 scripts/webrtc-apm 后再跑。
# 需要 Xcode、meson、ninja。
set -euo pipefail
cd "$(dirname "$0")/.."
repo_dir="$PWD"
commit=846fe90a289f58b7c9303a635142aa2c7caa93e5 # v2.1
export MACOSX_DEPLOYMENT_TARGET=27.0

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git init -q "$work/src"
cd "$work/src"
git fetch -q --depth 1 https://gitlab.freedesktop.org/pulseaudio/webrtc-audio-processing.git "$commit"
git checkout -q FETCH_HEAD

# abseil 由仓库内的 wrap 文件按哈希下载，不用本机安装的版本。
meson setup build --buildtype=release -Db_ndebug=true -Dneon=enabled \
  -Ddefault_library=static --wrap-mode=forcefallback
ninja -C build

xcrun clang++ -std=c++17 -O2 -DNDEBUG -DWEBRTC_POSIX -DWEBRTC_MAC -arch arm64 \
  -I"$repo_dir/scripts/webrtc-apm" -Iwebrtc -Isubprojects/abseil-cpp-20240722.0 \
  -c "$repo_dir/scripts/webrtc-apm/WebRTCAPM.cc" -o shim.o

# 合成一个目标文件，只导出 C 接口，WebRTC 与 abseil 的符号不外露。
archives=()
while IFS= read -r archive; do archives+=("$archive"); done < <(find build -name '*.a')
printf '%s\n' _webrtc_apm_create _webrtc_apm_destroy _webrtc_apm_process > exports.txt
xcrun ld -r -arch arm64 -platform_version macos 27.0 27.0 \
  -exported_symbols_list exports.txt -o merged.o shim.o "${archives[@]}"
xcrun strip -S -x merged.o
xcrun libtool -static -no_warning_for_no_symbols -o libWebRTCAPM.a merged.o

mkdir headers
cp "$repo_dir"/scripts/webrtc-apm/{WebRTCAPM.h,module.modulemap} headers/
rm -rf "$repo_dir/Vendor/WebRTCAPM.xcframework"
mkdir -p "$repo_dir/Vendor"
xcodebuild -create-xcframework -library libWebRTCAPM.a -headers headers \
  -output "$repo_dir/Vendor/WebRTCAPM.xcframework"
