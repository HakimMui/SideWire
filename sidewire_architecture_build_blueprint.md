# Project Blueprint: SideWire (Wired macOS-to-Android Extended Display)

## 1. Ringkasan Proyek & Tujuan Utama
**SideWire** adalah aplikasi *extended display* kabel (USB) dengan latensi ultra-rendah (< 15ms) yang menghubungkan macOS ke tablet Android (khususnya perangkat Huawei HarmonyOS/EMUI dengan port USB 2.0), meniru pengalaman Apple Sidecar tanpa memerlukan layanan Google (GMS) atau koneksi Wi-Fi.

### Prinsip Desain Utama (V1 / MVP)
1. **Zero-Delay Pipeline:** Menghilangkan semua *buffering* yang tidak perlu (tanpa B-frames, `TCP_NODELAY` aktif, *zero-copy hardware decoding* ke `SurfaceView`).
2. **Retina / HiDPI Clarity:** Menggunakan `CGVirtualDisplay` dengan mode HiDPI (2x scaling) dan encoding HEVC (H.265) 35 Mbps via Apple `VideoToolbox`.
3. **Sidecar-like UX:** Aplikasi macOS berjalan ringan di *Menu Bar*. Otomatis mendeteksi koneksi USB via `adb`, meluncurkan aplikasi di tablet secara otomatis, dan membersihkan *virtual display* saat kabel dicabut.
4. **No Touch (V1):** Fokus 100% pada kestabilan visual, ketajaman teks, dan latensi kursor.

---

## 2. Struktur Monorepo
Gunakan struktur direktori berikut agar agen AI di Antigravity dapat membangun kedua proyek secara terisolasi namun terkoordinasi:

```text
SideWire/
├── SPEC_SIDEWIRE.md             # Dokumen spesifikasi utama ini
├── macOS-Sender/                # Proyek macOS (Swift + SwiftUI + AppKit)
│   ├── SideWireMac.xcodeproj
│   └── SideWireMac/
│       ├── App/
│       │   └── SideWireMacApp.swift       # Entry point MenuBarExtra
│       ├── Core/
│       │   ├── VirtualDisplayManager.swift # CGVirtualDisplay (HiDPI)
│       │   ├── ScreenCaptureEngine.swift   # ScreenCaptureKit stream
│       │   ├── VideoEncoder.swift          # VideoToolbox HEVC/H.264
│       │   └── ADBBridgeManager.swift      # USB device watcher & adb forward
│       ├── Network/
│       │   └── USBStreamClient.swift       # Low-latency TCP Socket sender
│       └── Resources/
│           └── adb                         # Bundled macOS adb binary
└── Android-Receiver/            # Proyek Android (Kotlin, minSdk 26, tanpa GMS)
    ├── build.gradle.kts
    └── app/src/main/
        ├── AndroidManifest.xml
        └── java/com/sidewire/receiver/
            ├── MainActivity.kt             # Fullscreen immersive + KeepScreenOn
            ├── Network/
            │   └── USBStreamServer.kt      # TCP ServerSocket pada port 27183
            └── Video/
                └── HardwareDecoder.kt      # MediaCodec direct-to-SurfaceView
```

---

## 3. Protokol Komunikasi (Binary Framing over TCP/ADB)
Koneksi dilakukan melalui *port forwarding* USB menggunakan ADB (`adb forward tcp:27183 tcp:27183`). Semua komunikasi menggunakan TCP Socket dengan `TCP_NODELAY = true`.

### A. Handshake Awal (Saat Koneksi Terbuka)
1. **Android Receiver** membuka `ServerSocket` di `127.0.0.1:27183` dan menunggu koneksi.
2. **macOS Sender** terhubung ke `127.0.0.1:27183` dan mengirimkan **16-byte Handshake Header**:
   - `Bytes 0..3`: Magic Bytes (`0x53 0x49 0x44 0x45` -> `"SIDE"`)
   - `Bytes 4..7`: Width layar virtual dalam piksel fisik (`UInt32`, Big-Endian)
   - `Bytes 8..11`: Height layar virtual dalam piksel fisik (`UInt32`, Big-Endian)
   - `Bytes 12..15`: Codec Type (`0x01` = H.264, `0x02` = HEVC/H.265)
3. **Android Receiver** membaca resolusi tersebut dan menginisialisasi `MediaCodec` sesuai resolusi & codec yang dikirim Mac.

### B. Packet Framing Video (Continuous Stream)
Setiap *encoded frame* (NAL Unit / Access Unit) dikirim dengan **12-byte Packet Header** diikuti *payload* data video:
- `Bytes 0..3`: Frame Type (`0x00` = Config/VPS/SPS/PPS, `0x01` = Keyframe/IDR, `0x02` = P-Frame)
- `Bytes 4..7`: Presentation Timestamp dalam milidetik (`UInt32`, Big-Endian)
- `Bytes 8..11`: Payload Size dalam byte (`UInt32`, Big-Endian)
- `Bytes 12..(12 + Payload Size)`: Raw Annex-B NAL Unit bytes.

---

## 4. Spesifikasi Teknis: macOS Sender (`macOS-Sender`)
- **Target OS:** macOS 13.0+ (Ventura/Sonoma/Sequoia), Apple Silicon & Intel.
- **UI:** `MenuBarExtra` (SwiftUI) dengan ikon monitor. Menampilkan status koneksi (*Disconnected*, *Waiting for Huawei Tablet*, *Connected - 60 FPS*), pilihan resolusi/skala HiDPI (misal: `2000x1200` @2x atau `2560x1600` @2x), dan tombol *Start/Stop Extend*.
- **Modul Kritis:**
  1. **`VirtualDisplayManager.swift`:**
     - Gunakan API `CGVirtualDisplay` dan `CGVirtualDisplayDescriptor` (bridging header Objective-C jika diperlukan karena API ini semi-private di macOS).
     - Setel `hiDPI = true` dan `modes` agar macOS mengenali layar sebagai layar Retina kedua.
  2. **`ScreenCaptureEngine.swift`:**
     - Gunakan `SCStream` dari framework `ScreenCaptureKit`.
     - Filter tangkapan layar khusus untuk `CGDirectDisplayID` milik layar virtual yang baru dibuat.
     - Setel `minimumFrameInterval = CMTime(value: 1, timescale: 60)` (60 FPS), `showsCursor = true`, `queueDepth = 2` (jangan lebih dari 2 agar tidak menumpuk *buffer*).
  3. **`VideoEncoder.swift`:**
     - Gunakan `VTCompressionSessionCreate` dengan codec `kCMVideoCodecType_HEVC` (fallback ke `H264` jika perlu).
     - Wajib setel properti *low-latency*:
       - `kVTCompressionPropertyKey_RealTime`: `kCFBooleanTrue`
       - `kVTCompressionPropertyKey_AllowFrameReordering`: `kCFBooleanFalse` (Matikan B-Frames)
       - `kVTCompressionPropertyKey_MaxKeyFrameInterval`: `60`
       - `kVTCompressionPropertyKey_AverageBitRate`: `35_000_000` (35 Mbps, optimal untuk kabel USB 2.0)
     - Konversi output `CMSampleBuffer` ke format **Annex-B** (`0x00 0x00 0x00 0x01` start codes) sebelum dikirim via TCP.
  4. **`ADBBridgeManager.swift`:**
     - Jalankan proses background (`Process`) memantau `adb devices` setiap 1.5 detik.
     - Saat device terdeteksi dengan status `device`:
       1. Jalankan `adb forward tcp:27183 tcp:27183`.
       2. Jalankan `adb shell am start -n com.sidewire.receiver/.MainActivity` untuk membangunkan layar tablet secara otomatis.
     - Saat device terputus, matikan `SCStream` dan hancurkan objek `CGVirtualDisplay` agar semua *window* macOS otomatis kembali ke layar utama.

---

## 5. Spesifikasi Teknis: Android Receiver (`Android-Receiver`)
- **Target OS:** Android 8.0+ (API 26+), dioptimalkan untuk **Huawei HarmonyOS / EMUI**.
- **Dependencies:** Nol dependensi pihak ketiga / Google Play Services. Murni Android SDK standar (`android.media.MediaCodec`, `android.view.SurfaceView`, `java.net.ServerSocket`).
- **UI & Manifest (`MainActivity.kt`):**
  - `android:screenOrientation="landscape"`
  - `window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)`
  - Sembunyikan Status Bar & Navigation Bar sepenuhnya (*Immersive Sticky Mode*).
  - Layout hanya berisi satu `SurfaceView` yang memenuhi 100% layar (tanpa padding/margin) dengan rasio aspek menyesuaikan layar tablet.
  - Saat belum terhubung, tampilkan overlay teks minimalis *"SideWire Ready — Hubungkan kabel USB ke Mac"* yang otomatis hilang begitu frame pertama masuk.
- **Modul Kritis:**
  1. **`USBStreamServer.kt`:**
     - Jalankan di *background thread* dengan prioritas tinggi (`Process.THREAD_PRIORITY_URGENT_DISPLAY`).
     - Inisialisasi `ServerSocket(27183)`, terima koneksi client, dan setel `socket.tcpNoDelay = true`.
     - Baca 16-byte Handshake Header untuk mendapatkan resolusi dan codec, lalu kirim sinyal ke `HardwareDecoder`.
     - Loop pembacaan 12-byte Packet Header menggunakan `DataInputStream.readFully()`, lalu alokasikan buffer untuk membaca payload NAL Unit dan langsung lempar ke antrean decoder.
  2. **`HardwareDecoder.kt`:**
     - Gunakan `MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC)`.
     - Konfigurasi `MediaFormat` dengan resolusi dari handshake dan aktifkan opsi latensi rendah jika didukung chipset (`KEY_LOW_LATENCY = 1`).
     - Hubungkan output langsung ke `surfaceView.holder.surface` (*zero-copy hardware rendering*).
     - Saat memasukkan data ke `inputBuffer`, langsung panggil `queueInputBuffer(..., presentationTimeUs = 0, flags)` dan di loop output panggil `releaseOutputBuffer(outputBufferIndex, true)` segera tanpa menunggu sinkronisasi jam (*render immediately*).

---

## 6. Panduan Persiapan Tablet Huawei (Wajib Sebelum Testing)
1. Buka **Settings > About tablet**, ketuk **Build number** 7 kali hingga *Developer Options* aktif.
2. Masuk ke **Settings > System & updates > Developer options**:
   - Aktifkan **USB debugging**.
   - Aktifkan **Allow ADB debugging in charge only mode** *(Wajib di perangkat Huawei agar koneksi tidak putus saat mode pengisian daya)*.
   - Matikan **Verify apps over USB** agar instalasi APK via Antigravity/ADB berjalan instan.

---

## 7. Prompt Eksekusi untuk Agent di Antigravity
Copy-paste instruksi berikut secara bertahap di chat Antigravity setelah menyimpan file `SPEC_SIDEWIRE.md` ini di root folder proyekmu:

### Tahap 1: Inisialisasi Proyek & Android Receiver
> "Baca file `@SPEC_SIDEWIRE.md`. Buatkan struktur folder monorepo `SideWire` dan bangun proyek lengkap `Android-Receiver` menggunakan Kotlin dan Android SDK standar (tanpa Google Play Services). Implementasikan `MainActivity.kt` dengan mode layar penuh imersif, `USBStreamServer.kt` dengan `TCP_NODELAY`, dan `HardwareDecoder.kt` yang me-render stream HEVC/H.264 Annex-B langsung ke `SurfaceView` dengan latensi minimal. Pastikan proyek bisa di-build menggunakan `./gradlew assembleDebug`."

### Tahap 2: Membangun macOS Sender
> "Berdasarkan `@SPEC_SIDEWIRE.md`, bangun aplikasi `macOS-Sender` menggunakan Swift dan SwiftUI (`MenuBarExtra`). Implementasikan bridging header Objective-C untuk `CGVirtualDisplay` dengan dukungan HiDPI, tangkapan layar via `ScreenCaptureKit`, hardware encoding HEVC real-time tanpa B-frames via `VideoToolbox` (output format Annex-B), dan `ADBBridgeManager` yang otomatis menjalankan `adb forward` serta meluncurkan `com.sidewire.receiver/.MainActivity` saat tablet terdeteksi."

### Tahap 3: Pengujian & Kalibrasi Latensi
> "Bantu saya menjalankan `./gradlew installDebug` untuk menginstal APK ke tablet Huawei yang terhubung via USB, lalu kompilasi dan jalankan `macOS-Sender`. Verifikasi log koneksi handshake 16-byte antara Mac dan tablet."