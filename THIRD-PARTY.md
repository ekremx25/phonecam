# Third-party code

## FFmpeg (LGPL 2.1 or later)

`PhoneCam.app` statically links a small build of [FFmpeg](https://ffmpeg.org) 9.1 (`libavcodec` + `libavutil`, the H.264
decoder only). FFmpeg is licensed under the GNU Lesser General Public License 2.1 or later; the full text is in
[LICENSES/FFmpeg-LGPL-2.1.txt](LICENSES/FFmpeg-LGPL-2.1.txt).

- The unmodified FFmpeg 9.1 source is attached to every GitHub release (`ffmpeg-9.1.tar.xz`) and is also at
  https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz.
- The exact configure line is in [tools/build-ffmpeg.sh](tools/build-ffmpeg.sh).
- To relink PhoneCam with a different or modified FFmpeg: build your FFmpeg into `toolchain/ffmpeg` (same layout as
  `tools/build-ffmpeg.sh` produces) and run `mac/build.sh`. The complete source of PhoneCam is in this repository.

FFmpeg is used without modification. NASM is used only as a build tool.

Nothing else is bundled: the macOS and Android frameworks PhoneCam uses are part of the operating systems.
