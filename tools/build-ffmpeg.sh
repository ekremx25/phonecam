#!/bin/zsh
# Downloads NASM and FFmpeg 9.1 sources and builds the small static FFmpeg (H.264 decoder only)
# that PhoneCam.app links, into toolchain/ffmpeg. Run once before mac/build.sh.
set -e
cd "${0:A:h}/.."
T=$PWD/toolchain; mkdir -p $T/dl $T/src
FFV=9.1; NASMV=3.02
[ -f $T/dl/ffmpeg-$FFV.tar.xz ] || curl -fL -o $T/dl/ffmpeg-$FFV.tar.xz https://ffmpeg.org/releases/ffmpeg-$FFV.tar.xz
[ -f $T/dl/nasm-$NASMV.tar.xz ] || curl -fL -o $T/dl/nasm-$NASMV.tar.xz https://www.nasm.us/pub/nasm/releasebuilds/$NASMV/nasm-$NASMV.tar.xz
if [ ! -x $T/nasm/bin/nasm ]; then
  rm -rf $T/src/nasm-$NASMV && tar -xJf $T/dl/nasm-$NASMV.tar.xz -C $T/src
  (cd $T/src/nasm-$NASMV && ./configure --prefix=$T/nasm && make -j8 && make install)
fi
rm -rf $T/src/ffmpeg-$FFV && tar -xJf $T/dl/ffmpeg-$FFV.tar.xz -C $T/src
cd $T/src/ffmpeg-$FFV
PATH=$T/nasm/bin:$PATH ./configure --prefix=$T/ffmpeg --disable-everything --disable-programs --disable-doc \
  --disable-network --disable-autodetect --enable-decoder=h264 --enable-parser=h264 --enable-static --disable-shared \
  --disable-avdevice --disable-avformat --disable-swresample --disable-swscale --disable-avfilter --enable-pthreads \
  --cc=clang --extra-cflags="-mmacosx-version-min=13.0"
PATH=$T/nasm/bin:$PATH make -j8 && make install
echo "FFmpeg $FFV built into $T/ffmpeg"
