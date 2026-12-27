#!/usr/bin/env bash
# Build the audio-only Media3 FFmpeg renderer. Its private static libraries
# must not resolve symbols from FFmpegKit, which uses a different codec build.
set -euo pipefail

output=$1
ndk=$2
media3=$3
shift 3
windows=0
case "$(uname -s)" in
    # Gradle passes Windows paths: backslashes break the globs below, and the
    # NDK's make.exe cannot read /c/... paths, so use C:/... paths.
    MINGW*|MSYS*|CYGWIN*) windows=1; output=$(cygpath -m "$output"); ndk=$(cygpath -m "$ndk") ;;
esac
script_dir=$(cd "$(dirname "$0")" && pwd)
work="$output/work"
java="$output/java/androidx/media3/decoder/ffmpeg"
mkdir -p "$work" "$java"

# Git Bash has sha256sum but not shasum.
sha256() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi
}

fetch() {
    local url=$1 dest=$2 expected=$3
    if [[ ! -f "$dest" ]] || [[ "$(sha256 "$dest" | cut -d' ' -f1)" != "$expected" ]]; then
        curl -fLsS --retry 3 "$url" -o "$dest.part"
        [[ "$(sha256 "$dest.part" | cut -d' ' -f1)" == "$expected" ]] || {
            echo "Checksum mismatch for $url" >&2
            exit 1
        }
        mv "$dest.part" "$dest"
    fi
}

# GNU tar on Windows reads "C:/..." as a remote host without --force-local.
tar_cmd=(tar)
(( windows )) && tar_cmd+=(--force-local)
revision=4374b419f9acaf0aa8be5328433cb62765718d85
source_dir="$work/FFmpeg-$revision"
fetch "https://codeload.github.com/ferrellsl/ffmpeg-ac4/tar.gz/$revision" "$work/ffmpeg.tar.gz" \
    18dcce166fecd8a1067246d7888ef522863140a7f67c3f5bd5ee476820cb4129
mkdir -p "$source_dir"
"${tar_cmd[@]}" -xzf "$work/ffmpeg.tar.gz" --strip-components=1 -C "$source_dir"
# The source archive records these shell tools as ordinary data files.
chmod +x "$source_dir/configure" "$source_dir"/ffbuild/*.sh

base="https://raw.githubusercontent.com/androidx/media/$media3/libraries/decoder_ffmpeg/src/main"
while read -r hash name; do
    fetch "$base/java/androidx/media3/decoder/ffmpeg/$name" "$work/$name" "$hash"
    cp "$work/$name" "$java/$name"
done <<'FILES'
64b5ff45fd9f60b6775d542bda141698e5d32cacdd04ddd96141e86f2c0a51f8 FfmpegAudioDecoder.java
230bcaef26ddd233f7f2ac0cdd7a5896d98e7d8dd8d4c9b2ea1942c483b05c48 FfmpegAudioRenderer.java
9e73968d0802b2d7f8add911ec4dc5a6e621777e997eca74332e173c5463ad7a FfmpegDecoderException.java
a0843232be53210aefe97d8bc0a0268ac781cc7ce72e2d47bf42cd07f8048880 FfmpegLibrary.java
FILES
patch -s -d "$java" -p0 < "$script_dir/media3_ac4.patch"
fetch "$base/jni/ffmpeg_jni.cc" "$work/ffmpeg_jni.cc" \
    68e6919f91cf810a86ee44ca8d045e60df2e45b31a75ed2985b8100043e4ad4b

tools=("$ndk"/toolchains/llvm/prebuilt/*/bin)
bin=${tools[0]}
if (( windows )); then
    # Git Bash has no make; the NDK ships one.
    export PATH="$(cygpath -u "$ndk")/prebuilt/windows-x86_64/bin:$PATH"
    # FFmpeg's configure mangles a Windows TMPDIR (C:\Users\...).
    export TMPDIR="$work/tmp"
    mkdir -p "$TMPDIR"
    # configure finds its source with pwd; give it C:/... so the Makefile it
    # writes is readable by the NDK's make.exe.
    pwd() { builtin pwd -W; }
    export -f pwd
fi
for abi in "$@"; do
    case "$abi" in
        arm64-v8a) arch=aarch64; target=aarch64-linux-android ;;
        armeabi-v7a) arch=arm; target=armv7a-linux-androideabi ;;
        *) echo "Unsupported Android ABI $abi" >&2; exit 1 ;;
    esac
    mkdir -p "$work/$abi" "$output/jni/$abi"
    cd "$work/$abi"
    cc="$bin/${target}24-clang"
    "$source_dir/configure" --target-os=android --arch="$arch" --enable-cross-compile \
        --cc="$cc" --ar="$bin/llvm-ar" --nm="$bin/llvm-nm" --ranlib="$bin/llvm-ranlib" \
        --strip="$bin/llvm-strip" --disable-everything --disable-autodetect --disable-programs \
        --disable-doc --disable-network --disable-avformat --disable-avdevice --disable-avfilter \
        --disable-swscale --disable-debug --enable-small --enable-pic --enable-swresample \
        --enable-decoder=ac3,eac3,ac4,alac --extra-cflags="-fvisibility=hidden -ffunction-sections -fdata-sections"
    make -s -j4
    "$bin/${target}24-clang++" -std=c++17 -Os -fvisibility=hidden -shared -static-libstdc++ \
        -idirafter . -idirafter "$source_dir" "$work/ffmpeg_jni.cc" \
        -Wl,--start-group libswresample/libswresample.a libavcodec/libavcodec.a libavutil/libavutil.a \
        -Wl,--end-group -Wl,--exclude-libs,ALL -Wl,-Bsymbolic -Wl,--gc-sections \
        -Wl,-z,max-page-size=16384 -Wl,--no-undefined -landroid -llog -lm -latomic \
        -o "$output/jni/$abi/libffmpegJNI.so"
done
