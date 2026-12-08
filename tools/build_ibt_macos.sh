#!/bin/bash
set -euo pipefail

if [[ "$#" != 2 ]]; then
    echo '用法：build_ibt_macos.sh <Marsyas 源码归档> <构建目录>' >&2
    exit 2
fi

readonly archive="$1"
readonly output="$2"
readonly commit='92df3ceaa94aa73a8bf03edf751a790bc87b157f'
mkdir -p "$output"
tar -xzf "$archive" -C "$output"
cmake -S "$output/marsyas-$commit" -B "$output/build" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
    -DMARSYAS_STATIC=ON -DMARSYAS_AUDIOIO=OFF -DMARSYAS_MIDIIO=OFF \
    -DWITH_QT=OFF -DWITH_SWIG=OFF -DWITH_VAMP=OFF -DWITH_PNG=OFF \
    -DWITH_SNDFILE=OFF -DWITH_MAD=OFF -DWITH_LAME=OFF
cmake --build "$output/build" --target ibt --parallel 6
