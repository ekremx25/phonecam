> ### Support
> **If this project helps you, a small donation would mean a lot: I'd like to buy a plane ticket to spend New Year's with my family. Thank you! 🙂**
>
> **PayPal:** [☕ $5](https://paypal.me/EdenEko/5USD) · [$10](https://paypal.me/EdenEko/10USD) · [$15](https://paypal.me/EdenEko/15USD) · [$20](https://paypal.me/EdenEko/20USD) · [any amount](https://paypal.me/EdenEko)
>
> **USDT (TRC20 / Tron): `TNgv4mS487ehi96rg5TF5Lgij9fbtASXMM`**
>
> **Send USDT on the TRC20 (Tron) network only; funds sent on another network can be lost.**

# PhoneCam

> ### Support
> **If this project helps you, a small donation would mean a lot: I'd like to buy a plane ticket to spend New Year's with my family. Thank you! 🙂**
>
> **USDT (TRC20 / Tron): `TNgv4mS487ehi96rg5TF5Lgij9fbtASXMM`**
>
> **Send USDT on the TRC20 (Tron) network only; funds sent on another network can be lost.**

Use an Android phone as a webcam, microphone and speaker on a Mac, over Wi-Fi.
The phone's camera shows up as a normal camera (**PhoneCam**) in Telegram, Zoom, OBS, FaceTime and browsers,
its microphone as **PhoneCam Mikrofon**, and **PhoneCam Hoparlör** plays the Mac's sound on the phone's loudspeaker.

*Türkçe açıklama aşağıda.*

## Downloads

From the [latest release](../../releases/latest):

| File | What it is |
|---|---|
| `PhoneCam-1.3.apk` | the Android app (Android 8 or newer) |
| `PhoneCam-1.3.dmg` | the Mac app with the camera extension, the audio driver and install / uninstall helpers |
| `ffmpeg-9.1.tar.xz` | the FFmpeg source the Mac app is built with (LGPL, see [THIRD-PARTY.md](THIRD-PARTY.md)) |

## What it does

- **Phone:** Camera2 to the phone's hardware H.264 encoder (1080p30, 6 Mbit/s CBR), straight from the camera to the encoder
  without copies; microphone with the phone's echo cancellation and noise suppression; sent over TCP. The phone finds the Mac
  by itself (Bonjour) or you type the Mac's IP. It only streams while some app on the Mac uses the camera, microphone or
  speaker, or while the PhoneCam window is open.
- **Mac:** receives and decodes the video (VideoToolbox hardware decode when the Mac offers it, otherwise a built-in FFmpeg
  decoder), hands the frames to a CoreMediaIO camera extension without copying them (IOSurface), and shows a GPU-drawn preview.
  A Core Audio driver provides the virtual microphone and speaker.
- **CPU on the Mac** (1080p30, measured on a Ryzen 9 7900X): about 3-4 % of one core with hardware decode, about 10-11 % with
  the FFmpeg decoder, about 1 % while nothing uses the camera.

## Requirements and limits (please read)

- **Mac:** macOS 13 or newer. The build is **x86_64 (Intel)**; Apple Silicon is untested.
- **Not signed by Apple.** The camera extension and the audio driver are ad-hoc signed. A standard Mac with System Integrity
  Protection (SIP) on will **refuse** the camera extension. It works on Macs where SIP / AMFI checks are relaxed (for example
  many Hackintosh setups). On a normal Mac, build it yourself and sign it with your own Apple Developer ID (see Build).
- **Android:** Android 8.0 (API 26) or newer, on the same Wi-Fi network as the Mac.
- Apps that were already open when the camera extension was installed or updated have to be restarted once to see PhoneCam.

## Install

**Phone:** install `PhoneCam-1.3.apk` (allow installing from unknown sources), open it, allow camera and microphone.
Hold the phone sideways (landscape).

**Mac:**
1. Open the DMG and drag **PhoneCam.app** to **Applications**.
2. Open PhoneCam from Applications and click **Kamera uzantısını kur** (install camera extension). Then in
   System Settings > General > Login Items & Extensions > Camera Extensions, switch **PhoneCam** on.
3. For sound: double-click **Install Audio Driver.command** in the DMG (asks for your password).
4. Open the PhoneCam app on the phone. If it does not find the Mac, type the Mac's IP address and tap **Bağlan** (connect).
5. In Telegram / Zoom / OBS choose **PhoneCam** as camera, **PhoneCam Mikrofon** as microphone and, if you want the sound
   on the phone, **PhoneCam Hoparlör** as speaker.

**Uninstall:** run **Uninstall PhoneCam.command** from the DMG, then delete the app on the phone.

## Build

Everything builds with the Xcode Command Line Tools (no Xcode, no Gradle).

```bash
tools/build-ffmpeg.sh        # once: downloads and builds NASM + the small FFmpeg into toolchain/
mac/build.sh                 # mac/build/PhoneCam.app (with the camera extension and the audio driver)
tools/setup-android-sdk.sh   # once: JDK 17 + Android SDK into toolchain/ (you accept the Android SDK licence)
android/build.sh             # android/build/PhoneCam.apk (signed with a local debug key it creates)
tools/make-release.sh        # dist/PhoneCam-<version>.dmg and .apk
```

To sign with your own identity, replace `codesign -s -` in `mac/build.sh` with your Developer ID and add your team ID to the
camera extension's mach service name and app group (`mac/Extension/Info.plist`, `mac/Extension/ext.entitlements`).

## Layout

| Path | Part |
|---|---|
| `android/` | the phone app (Java, Camera2 + MediaCodec, AudioRecord / AudioTrack) |
| `mac/App/` | the Mac app: network, decoding, preview, audio bridge |
| `mac/Extension/` | the CoreMediaIO camera extension (a sink stream fed by the app, a source stream for other apps) |
| `mac/AudioDriver/` | the Core Audio (AudioServerPlugIn) driver with two loopback devices |
| `mac/FFDec/` | the small C wrapper around FFmpeg's H.264 decoder |
| `mac/TestSender/` | a fake phone for testing without a phone (test pattern + tone) |

Protocol (TCP port 52700): phone to Mac `[u32 length][u8 type][u8 flags][u64 pts][payload]`, type 1 codec config, 2 video
frame, 3 hello, 4 microphone (s16 mono 48 kHz), 5 encoder report. Mac to phone: one-byte commands `S` start, `P` pause,
`K` key frame, `M`/`m` microphone on/off, `H`/`h` speaker on/off, `C` encoder config, `D` bitrate mode, `A` + length + audio.

## License

MIT, see [LICENSE](LICENSE). The Mac app contains FFmpeg (LGPL 2.1+), see [THIRD-PARTY.md](THIRD-PARTY.md).

---

## Türkçe

Android telefonu Mac'te Wi-Fi üzerinden webcam, mikrofon ve hoparlör olarak kullanır. Telefonun kamerası Telegram, Zoom, OBS
ve tarayıcılarda **PhoneCam** adıyla, mikrofonu **PhoneCam Mikrofon** adıyla görünür; **PhoneCam Hoparlör** seçilince
Mac'in sesi telefonun hoparlöründen çıkar.

**Önemli:** Kamera uzantısı ve ses sürücüsü Apple imzalı değil. SIP açık olan normal bir Mac kamera uzantısını kabul etmez;
SIP / AMFI kontrolleri gevşetilmiş Mac'lerde (örneğin birçok Hackintosh) çalışır. Derleme Intel (x86_64) içindir.

**Kurulum:**
1. Telefona `PhoneCam-1.3.apk`'yı kurun, açın, kamera ve mikrofon izni verin. Telefonu yatay tutun.
2. DMG'deki **PhoneCam.app**'i Uygulamalar klasörüne sürükleyin, açın, **Kamera uzantısını kur**'a basın.
   Sistem Ayarları > Genel > Giriş Öğeleri ve Uzantılar > Kamera Uzantıları'nda **PhoneCam**'i açın.
3. Ses için DMG'deki **Install Audio Driver.command**'a çift tıklayın (parola ister).
4. Telefondaki uygulama Mac'i kendisi bulur; bulamazsa Mac'in IP adresini yazıp **Bağlan**'a basın.
5. Telegram / Zoom / OBS'de kamera olarak **PhoneCam**, mikrofon olarak **PhoneCam Mikrofon**, istenirse hoparlör olarak
   **PhoneCam Hoparlör** seçin.

Telefon yalnızca Mac'te bir uygulama kamerayı, mikrofonu ya da hoparlörü kullanırken (veya PhoneCam penceresi açıkken) yayın
yapar. Mac'te işlemci kullanımı donanım çözmeyle ~%3-4, FFmpeg çözücüyle ~%10-11, boştayken ~%1.
