package com.phonecam;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.hardware.camera2.*;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.NoiseSuppressor;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.*;
import android.util.Log;
import android.util.Range;
import android.util.Size;
import android.view.*;
import android.widget.*;

import java.io.*;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * PhoneCam: Camera2 -> MediaCodec H.264 (hardware, surface input, no copies) -> TCP to the Mac.
 * Wire format phone -> Mac: [u32 len][u8 type][u8 flags][u64 ptsUs][payload]; type 1 config, 2 frame, 3 hello.
 * Mac -> phone: 'S' start, 'P' pause, 'K' keyframe.
 */
public class MainActivity extends Activity implements SurfaceHolder.Callback {
    static final String TAG = "PhoneCam";
    static final int PORT = 52700;
    static final String SERVICE = "_phonecam._tcp.";

    TextView status; EditText ipField; SurfaceView preview; View dimCover;
    SharedPreferences prefs;
    HandlerThread camThread, encThread; Handler camH, encH;
    final Handler ui = new Handler(Looper.getMainLooper());

    volatile Socket socket; volatile DataOutputStream out;
    volatile boolean macWants = false, resumed = false, running = false, quitting = false;
    String macName = null;
    boolean front = false;
    volatile int cfgProfile = 0, cfgBitrate = 0, cfgMode = 2;

    CameraDevice camera; CameraCaptureSession session; MediaCodec encoder; Surface encSurface;
    Size size = new Size(1920, 1080);
    WifiManager.WifiLock wifiLock; WifiManager.MulticastLock mcLock;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        final SharedPreferences cp = getSharedPreferences("pc", MODE_PRIVATE);
        final Thread.UncaughtExceptionHandler prev = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((t, e) -> {
            StringWriter sw = new StringWriter(); e.printStackTrace(new PrintWriter(sw));
            cp.edit().putString("crash", sw.toString()).commit();
            if (prev != null) prev.uncaughtException(t, e);
        });
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        prefs = getSharedPreferences("pc", MODE_PRIVATE);
        front = prefs.getBoolean("front", false);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        preview = new SurfaceView(this);
        preview.getHolder().addCallback(this);
        root.addView(preview, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        dimCover = new View(this); dimCover.setBackgroundColor(Color.BLACK); dimCover.setVisibility(View.GONE);
        dimCover.setOnClickListener(v -> setDim(false));
        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL); bar.setBackgroundColor(0x99000000); bar.setPadding(16, 8, 16, 8);
        status = new TextView(this); status.setTextColor(Color.WHITE); status.setText("Başlıyor…");
        bar.addView(status, new LinearLayout.LayoutParams(0, -2, 1));
        ipField = new EditText(this); ipField.setHint("Mac IP (boş = otomatik)"); ipField.setSingleLine();
        ipField.setTextColor(Color.WHITE); ipField.setHintTextColor(Color.GRAY); ipField.setText(prefs.getString("ip", ""));
        bar.addView(ipField, new LinearLayout.LayoutParams(360, -2));
        Button connect = new Button(this); connect.setText("Bağlan");
        connect.setOnClickListener(v -> { prefs.edit().putString("ip", ipField.getText().toString().trim()).apply(); dropSocket(); });
        bar.addView(connect);
        Button flip = new Button(this); flip.setText("Ön/Arka");
        flip.setOnClickListener(v -> { front = !front; prefs.edit().putBoolean("front", front).apply(); camH.post(() -> { stopCamera(); applyState(); }); });
        bar.addView(flip);
        Button dim = new Button(this); dim.setText("Karart");
        dim.setOnClickListener(v -> setDim(true));
        bar.addView(dim);
        root.addView(bar, new FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM));
        root.addView(dimCover, new FrameLayout.LayoutParams(-1, -1));
        setContentView(root);
        String crash = prefs.getString("crash", null);
        if (crash != null) { status.setText("Önceki çökme: " + crash.substring(0, Math.min(400, crash.length()))); prefs.edit().remove("crash").apply(); }

        camThread = new HandlerThread("cam"); camThread.start(); camH = new Handler(camThread.getLooper());
        encThread = new HandlerThread("enc", android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY); encThread.start(); encH = new Handler(encThread.getLooper());

        WifiManager wm = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        wifiLock = wm.createWifiLock(Build.VERSION.SDK_INT >= 29 ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY : WifiManager.WIFI_MODE_FULL_HIGH_PERF, "phonecam");
        try { wifiLock.acquire(); } catch (Exception e) { Log.w(TAG, "wifilock " + e); }
        mcLock = wm.createMulticastLock("phonecam"); mcLock.setReferenceCounted(false);

        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED
                || checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
            requestPermissions(new String[]{Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO}, 1);
        new Thread(this::netLoop, "net").start();
    }

    void setDim(boolean on) {
        WindowManager.LayoutParams lp = getWindow().getAttributes();
        lp.screenBrightness = on ? 0.01f : WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE;
        getWindow().setAttributes(lp);
        dimCover.setVisibility(on ? View.VISIBLE : View.GONE);
    }

    void setStatus(String s) { ui.post(() -> status.setText(s)); }

    @Override public void onRequestPermissionsResult(int rc, String[] p, int[] r) { camH.post(this::applyState); }
    @Override protected void onResume() { super.onResume(); resumed = true; camH.post(this::applyState); }
    @Override protected void onPause() { super.onPause(); resumed = false; camH.post(this::applyState); }
    @Override protected void onDestroy() {
        quitting = true; dropSocket(); camH.post(this::stopCamera); setMic(false); setSpeaker(false);
        try { if (wifiLock.isHeld()) wifiLock.release(); mcLock.release(); } catch (Exception ignored) {}
        super.onDestroy();
    }

    // ---- network -------------------------------------------------------

    void netLoop() {
        while (!quitting) {
            try {
                InetSocketAddress addr = findMac();
                if (addr == null) { setStatus("Mac bulunamadı (PhoneCam.app açık mı, aynı Wi-Fi mı?)"); SystemClock.sleep(2000); continue; }
                setStatus("Bağlanıyor: " + addr.getAddress().getHostAddress());
                Socket s = new Socket();
                s.setTcpNoDelay(true); s.setSendBufferSize(1 << 20);
                s.connect(addr, 4000);
                socket = s;
                out = new DataOutputStream(new BufferedOutputStream(s.getOutputStream(), 1 << 18));
                send(3, 0, 0, (Build.MANUFACTURER + " " + Build.MODEL + "|" + size.getWidth() + "x" + size.getHeight() + "|v1.3").getBytes("UTF-8"), 0, -1);
                macName = addr.getAddress().getHostAddress();
                setStatus("Bağlı: " + macName + " (beklemede)");
                DataInputStream in = new DataInputStream(new BufferedInputStream(s.getInputStream(), 1 << 16));
                byte[] pcm = new byte[1 << 16];
                int c;
                while ((c = in.read()) >= 0) {
                    if (c == 'S') { macWants = true; camH.post(this::applyState); }
                    else if (c == 'P') { macWants = false; camH.post(this::applyState); }
                    else if (c == 'K') { encH.post(this::requestKeyframe); }
                    else if (c == 'M') setMic(true);
                    else if (c == 'm') setMic(false);
                    else if (c == 'H') setSpeaker(true);
                    else if (c == 'h') setSpeaker(false);
                    else if (c == 'C') {   // encoder config: u8 profile (0 default, 1 baseline, 2 main, 3 high), u32 bitrate
                        int prof = in.readUnsignedByte(); int br = in.readInt();
                        if (prof != cfgProfile || br != cfgBitrate) {
                            cfgProfile = prof; cfgBitrate = br;
                            camH.post(() -> { if (running) { stopCamera(); applyState(); } });
                        }
                    }
                    else if (c == 'D') {   // bitrate mode: 0 phone default, 1 VBR, 2 CBR, 3 CQ
                        int m = in.readUnsignedByte();
                        if (m != cfgMode) { cfgMode = m; camH.post(() -> { if (running) { stopCamera(); applyState(); } }); }
                    }
                    else if (c == 'A') {
                        int n = in.readUnsignedShort();
                        in.readFully(pcm, 0, n);
                        AudioTrack t = track;
                        if (t != null) t.write(pcm, 0, n, AudioTrack.WRITE_NON_BLOCKING);
                    }
                }
            } catch (IOException e) {
                Log.w(TAG, "net: " + e);
            }
            dropSocket();
            macWants = false; camH.post(this::applyState);
            setMic(false); setSpeaker(false);
            if (!quitting) { setStatus("Bağlantı koptu, yeniden deneniyor…"); SystemClock.sleep(1000); }
        }
    }

    void dropSocket() {
        Socket s = socket; socket = null; out = null;
        if (s != null) try { s.close(); } catch (IOException ignored) {}
    }

    InetSocketAddress findMac() {
        String ip = prefs.getString("ip", "");
        if (!ip.isEmpty()) return new InetSocketAddress(ip, PORT);
        final Object lock = new Object();
        final InetSocketAddress[] found = {null};
        NsdManager nsd = (NsdManager) getSystemService(Context.NSD_SERVICE);
        try { mcLock.acquire(); } catch (Exception ignored) {}
        NsdManager.DiscoveryListener dl = new NsdManager.DiscoveryListener() {
            public void onStartDiscoveryFailed(String t, int e) { synchronized (lock) { lock.notifyAll(); } }
            public void onStopDiscoveryFailed(String t, int e) {}
            public void onDiscoveryStarted(String t) {}
            public void onDiscoveryStopped(String t) {}
            public void onServiceLost(NsdServiceInfo i) {}
            public void onServiceFound(NsdServiceInfo i) {
                nsd.resolveService(i, new NsdManager.ResolveListener() {
                    public void onResolveFailed(NsdServiceInfo i, int e) {}
                    public void onServiceResolved(NsdServiceInfo i) {
                        synchronized (lock) { if (found[0] == null) found[0] = new InetSocketAddress(i.getHost(), i.getPort()); lock.notifyAll(); }
                    }
                });
            }
        };
        setStatus("Mac aranıyor…");
        try {
            nsd.discoverServices(SERVICE, NsdManager.PROTOCOL_DNS_SD, dl);
            synchronized (lock) { if (found[0] == null) lock.wait(6000); }
        } catch (Exception ignored) {
        } finally {
            try { nsd.stopServiceDiscovery(dl); } catch (Exception ignored) {}
            try { mcLock.release(); } catch (Exception ignored) {}
        }
        return found[0];
    }

    /** Writes one message; returns false when the socket is gone. */
    boolean send(int type, int flags, long ptsUs, byte[] buf, int off, int len) {
        DataOutputStream o = out;
        if (o == null) return false;
        if (len < 0) len = buf.length;
        try {
            synchronized (o) {
                o.writeInt(len); o.writeByte(type); o.writeByte(flags); o.writeLong(ptsUs);
                o.write(buf, off, len); o.flush();
            }
            return true;
        } catch (IOException e) { dropSocket(); return false; }
    }

    // ---- camera + encoder ---------------------------------------------

    void applyState() {
        boolean want = macWants && resumed && out != null
                && checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED;
        if (want && !running) startCamera();
        else if (!want && running) { stopCamera(); if (out != null) setStatus("Bağlı: " + macName + " (beklemede)"); }
    }

    String pickCamera(CameraManager cm) throws CameraAccessException {
        String any = null;
        for (String id : cm.getCameraIdList()) {
            Integer f = cm.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING);
            if (f == null) continue;
            if (any == null) any = id;
            if ((f == CameraCharacteristics.LENS_FACING_FRONT) == front) return id;
        }
        return any;
    }

    void startCamera() {
        running = true;
        try {
            CameraManager cm = (CameraManager) getSystemService(Context.CAMERA_SERVICE);
            String id = pickCamera(cm);
            CameraCharacteristics ch = cm.getCameraCharacteristics(id);
            StreamConfigurationMap map = ch.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            List<Size> sizes = Arrays.asList(map.getOutputSizes(MediaCodec.class));
            size = sizes.contains(new Size(1920, 1080)) ? new Size(1920, 1080) : new Size(1280, 720);
            Range<Integer> fps = null;
            for (Range<Integer> r : ch.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES))
                if (r.getUpper() == 30 && (fps == null || r.getLower() > fps.getLower())) fps = r;
            final Range<Integer> fpsRange = fps;

            MediaFormat fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, size.getWidth(), size.getHeight());
            fmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            int br = cfgBitrate > 0 ? cfgBitrate : (size.getWidth() >= 1920 ? 8_000_000 : 4_000_000);
            fmt.setInteger(MediaFormat.KEY_BIT_RATE, br);
            if (cfgProfile == 1) { fmt.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline); fmt.setInteger(MediaFormat.KEY_LEVEL, MediaCodecInfo.CodecProfileLevel.AVCLevel4); }
            if (cfgProfile == 2) { fmt.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileMain); fmt.setInteger(MediaFormat.KEY_LEVEL, MediaCodecInfo.CodecProfileLevel.AVCLevel4); }
            if (cfgProfile == 3) { fmt.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh); fmt.setInteger(MediaFormat.KEY_LEVEL, MediaCodecInfo.CodecProfileLevel.AVCLevel4); }
            fmt.setInteger(MediaFormat.KEY_FRAME_RATE, 30);
            fmt.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);
            if ((cfgMode & 0x80) == 0) fmt.setInteger(MediaFormat.KEY_PRIORITY, 0);
            if ((cfgMode & 0x40) == 0 && Build.VERSION.SDK_INT >= 30) fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            final MediaCodec enc = encoder;
            try {
                MediaCodecInfo.EncoderCapabilities ec = enc.getCodecInfo().getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC).getEncoderCapabilities();
                int mm = cfgMode & 3;
                int mode = mm == 1 ? MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR
                         : mm == 2 ? MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR
                         : mm == 3 ? MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CQ : -1;
                if (mode >= 0 && ec.isBitrateModeSupported(mode)) fmt.setInteger(MediaFormat.KEY_BITRATE_MODE, mode);
            } catch (Exception e) { Log.w(TAG, "bitrate mode " + e); }
            enc.setCallback(new MediaCodec.Callback() {
                byte[] tmp = new byte[1 << 20];
                @Override public void onInputBufferAvailable(MediaCodec c, int i) {}
                @Override public void onOutputBufferAvailable(MediaCodec c, int i, MediaCodec.BufferInfo info) {
                    try {
                        ByteBuffer bb = c.getOutputBuffer(i);
                        if (bb != null && info.size > 0) {
                            if (tmp.length < info.size) tmp = new byte[info.size * 2];
                            bb.position(info.offset); bb.get(tmp, 0, info.size);
                            boolean cfg = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                            boolean key = (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0;
                            send(cfg ? 1 : 2, key ? 1 : 0, info.presentationTimeUs, tmp, 0, info.size);
                        }
                        c.releaseOutputBuffer(i, false);
                    } catch (IllegalStateException ignored) {}
                }
                @Override public void onError(MediaCodec c, MediaCodec.CodecException e) { Log.e(TAG, "codec", e); }
                @Override public void onOutputFormatChanged(MediaCodec c, MediaFormat f) {}
            }, encH);
            enc.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            encSurface = enc.createInputSurface();
            enc.start();
            // Many encoders only honour the bitrate when it is also set while running.
            try { Bundle bp = new Bundle(); bp.putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, br); enc.setParameters(bp); } catch (Exception ignored) {}
            String info = "enc " + enc.getName() + " " + size.getWidth() + "x" + size.getHeight() + " br=" + br + " mode=" + cfgMode
                    + " in=" + fmt.toString();
            byte[] ib = info.getBytes("UTF-8"); send(5, 0, 0, ib, 0, ib.length);

            cm.openCamera(id, new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice cd) {
                    if (!running) { cd.close(); return; }
                    camera = cd;
                    try {
                        List<Surface> targets = new ArrayList<>();
                        targets.add(encSurface);
                        SurfaceHolder h = preview.getHolder();
                        Surface ps = h.getSurface();
                        if (ps != null && ps.isValid()) targets.add(ps);
                        cd.createCaptureSession(targets, new CameraCaptureSession.StateCallback() {
                            @Override public void onConfigured(CameraCaptureSession s) {
                                if (!running) { s.close(); return; }
                                session = s;
                                try {
                                    CaptureRequest.Builder rb = cd.createCaptureRequest(CameraDevice.TEMPLATE_RECORD);
                                    for (Surface t : targets) rb.addTarget(t);
                                    if (fpsRange != null) rb.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, fpsRange);
                                    rb.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO);
                                    s.setRepeatingRequest(rb.build(), null, camH);
                                    setStatus("Yayında → " + macName + "  " + size.getWidth() + "x" + size.getHeight() + " " + (front ? "ön" : "arka") + " kamera");
                                } catch (Exception e) { Log.e(TAG, "repeat", e); }
                            }
                            @Override public void onConfigureFailed(CameraCaptureSession s) { setStatus("Kamera oturumu açılamadı"); }
                        }, camH);
                    } catch (Exception e) { Log.e(TAG, "session", e); setStatus("Kamera hatası: " + e.getMessage()); }
                }
                @Override public void onDisconnected(CameraDevice cd) { cd.close(); camera = null; camH.post(() -> { stopCamera(); }); }
                @Override public void onError(CameraDevice cd, int e) { cd.close(); camera = null; setStatus("Kamera hatası " + e); camH.post(() -> stopCamera()); }
            }, camH);
        } catch (Exception e) {
            Log.e(TAG, "start", e); setStatus("Başlatılamadı: " + e.getMessage()); stopCamera();
        }
    }

    void stopCamera() {
        running = false;
        if (session != null) { try { session.close(); } catch (Exception ignored) {} session = null; }
        if (camera != null) { camera.close(); camera = null; }
        final MediaCodec enc = encoder; encoder = null;
        if (enc != null) encH.post(() -> { try { enc.stop(); } catch (Exception ignored) {} enc.release(); });
        if (encSurface != null) { encSurface.release(); encSurface = null; }
    }

    void requestKeyframe() {
        MediaCodec enc = encoder;
        if (enc == null) return;
        Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
        try { enc.setParameters(p); } catch (Exception ignored) {}
    }

    // ---- audio: phone mic -> Mac, Mac sound -> phone loudspeaker ------------

    volatile boolean micOn = false;
    Thread micThread; volatile AudioTrack track;

    synchronized void updateAudioMode() {
        AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
        if (micOn || track != null) {
            am.setMode(AudioManager.MODE_IN_COMMUNICATION);
            boolean done = false;
            if (Build.VERSION.SDK_INT >= 31) {
                for (AudioDeviceInfo d : am.getAvailableCommunicationDevices())
                    if (d.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER) { done = am.setCommunicationDevice(d); break; }
            }
            if (!done) am.setSpeakerphoneOn(true);
        } else {
            if (Build.VERSION.SDK_INT >= 31) am.clearCommunicationDevice(); else am.setSpeakerphoneOn(false);
            am.setMode(AudioManager.MODE_NORMAL);
        }
    }

    synchronized void setMic(boolean on) {
        if (on == micOn) return;
        if (on && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return;
        micOn = on;
        updateAudioMode();
        if (on) {
            micThread = new Thread(this::micLoop, "mic");
            micThread.start();
        }
    }

    void micLoop() {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO);
        int min = AudioRecord.getMinBufferSize(48000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
        AudioRecord rec;
        try {
            rec = new AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, 48000,
                    AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, Math.max(min, 9600) * 2);
        } catch (SecurityException e) { micOn = false; return; }
        AcousticEchoCanceler aec = AcousticEchoCanceler.isAvailable() ? AcousticEchoCanceler.create(rec.getAudioSessionId()) : null;
        if (aec != null) aec.setEnabled(true);
        NoiseSuppressor ns = NoiseSuppressor.isAvailable() ? NoiseSuppressor.create(rec.getAudioSessionId()) : null;
        if (ns != null) ns.setEnabled(true);
        byte[] buf = new byte[960];   // 10 ms
        rec.startRecording();
        while (micOn) {
            int n = rec.read(buf, 0, buf.length);
            if (n > 0 && !send(4, 0, 0, buf, 0, n)) break;
        }
        rec.stop(); rec.release();
        if (aec != null) aec.release();
        if (ns != null) ns.release();
    }

    synchronized void setSpeaker(boolean on) {
        if (on == (track != null)) return;
        if (on) {
            int min = AudioTrack.getMinBufferSize(48000, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
            AudioTrack t = new AudioTrack.Builder()
                    .setAudioAttributes(new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(48000)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                    .setBufferSizeInBytes(Math.max(min, 9600) * 2)
                    .setTransferMode(AudioTrack.MODE_STREAM).build();
            t.play();
            track = t;
        } else {
            AudioTrack t = track; track = null;
            t.stop(); t.release();
        }
        updateAudioMode();
    }

    // Preview surface: restart the camera so the preview target is (re)attached.
    @Override public void surfaceCreated(SurfaceHolder h) { h.setFixedSize(size.getWidth(), size.getHeight()); camH.post(() -> { if (running) { stopCamera(); applyState(); } }); }
    @Override public void surfaceChanged(SurfaceHolder h, int f, int w, int hh) {}
    @Override public void surfaceDestroyed(SurfaceHolder h) { camH.post(() -> { if (running) { stopCamera(); applyState(); } }); }
}
