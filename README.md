# SideWire

**Wired macOS-to-Android Extended Display** — pengalaman *extended display* kabel (USB) mirip Apple Sidecar dengan latensi ultra-rendah untuk tablet Android (dioptimalkan untuk Huawei HarmonyOS/EMUI tanpa Google Play Services maupun Wi-Fi).

---

## Fitur Utama

### Display & Video Pipeline
- **Dual Transport (USB + Direct Wi-Fi):** Mendukung koneksi kabel USB (`adb forward tcp:27183`) maupun **Direct Wi-Fi LAN / Hotspot** (`0.0.0.0:27183`) dengan **UDP Auto-Discovery** (port `27184`) dan input IP manual — cocok saat MacBook memakai baterai dan tidak ingin tersedot arus charging USB.
- **HiDPI / Retina Virtual Display:** Menggunakan `CGVirtualDisplay` (via Objective-C shim) dengan mode 2x Retina scaling dan *auto-match* resolusi tablet melalui `adb shell wm size` atau UDP discovery.
- **Hardware Real-Time Encoding & Decoding:** Apple `VideoToolbox` (HEVC / H.264, tanpa B-frames, `MaxFrameDelayCount = 0`) → raw Annex-B over TCP (`TCP_NODELAY`) → Android `MediaCodec` *zero-copy* langsung ke `SurfaceView`.
- **Landscape & Portrait Penuh:** Mendukung orientasi *Landscape* maupun *Portrait* penuh (tanpa *letterbox*) dari sisi macOS maupun tombol rotasi di tablet (*Auto Landscape, Landscape 0°, Landscape 180°, Portrait, Auto Semua*).
- **Live Color Warmth (True Tone Match):** Shader GPU Apple Silicon (`Metal`) langsung pada frame NV12 untuk menyamakan *white point* tablet dengan True Tone MacBook secara *real-time* (hitam tetap pekat), lengkap dengan preset *Native / Warm / True Tone*.
- **Tablet Only Mode:** Memindahkan *Main Display* (Menu Bar & Dock) ke tablet, mematikan *backlight* layar internal MacBook ke 0%, mengunci kursor di layar tablet, dan otomatis menyalakan kembali layar MacBook saat berhenti atau kabel USB dicabut.

### Touch & Virtual Keyboard (Full-Duplex USB)
- **Touch-Scroll Mode (Default):**
  - Geser 1 jari: *scroll* halaman dengan *momentum/inertia* halus.
  - Tap 1 jari: klik kiri (*double-tap* = *double-click*).
  - *Double-tap* & tahan lalu geser: *drag* window / blok teks.
  - Tahan 1 jari (~0,45 detik): klik kanan + haptic feedback.
  - Pinch 2 jari: Zoom In / Out (`⌘+` / `⌘-`).
  - Geser 2 jari: *scroll* 2 jari.
  - Tap 3 jari: memunculkan bar kontrol di tablet (*Rotasi*, *Mode Sentuh*, *Keyboard*).
- **Mouse Drag Mode:** Opsi alternatif untuk *drag* langsung dengan 1 jari.
- **Keyboard Virtual Tablet → Mac:** Menggunakan keyboard sentuh bawaan Android (minim lag, `adjustNothing` agar layar tidak berubah ukuran) + baris shortcut cepat macOS (`Esc`, `Tab`, `⌘A`, `⌘C`, `⌘V`, `⌘Z`, panah `← → ↑ ↓`).

---

## Struktur Proyek

```text
.
├── README.md
├── sidewire_architecture_build_blueprint.md
├── macOS-Sender/                        # Swift + SwiftUI (MenuBarExtra) + ObjC Shim + Metal
│   ├── Package.swift
│   ├── Resources/Info.plist
│   ├── scripts/build-app.sh             # Build & codesign SideWire.app (auto-bundle adb)
│   └── Sources/
│       ├── CGVirtualDisplayShim/        # Objective-C wrapper untuk private CGVirtualDisplay API
│       └── SideWireMac/
│           ├── App/
│           │   ├── SideWireMacApp.swift
│           │   └── SideWireCoordinator.swift
│           ├── Core/
│           │   ├── VirtualDisplayManager.swift
│           │   ├── ScreenCaptureEngine.swift
│           │   ├── VideoEncoder.swift
│           │   ├── ColorWarmthProcessor.swift
│           │   ├── BuiltInDisplayController.swift
│           │   ├── TouchInputInjector.swift
│           │   └── ADBBridgeManager.swift
│           └── Network/
│               └── USBStreamClient.swift
└── Android-Receiver/                    # Kotlin, Pure Android SDK (minSdk 26, zero GMS)
    ├── build.gradle.kts
    ├── settings.gradle.kts
    └── app/src/main/
        ├── AndroidManifest.xml
        └── java/com/sidewire/receiver/
            ├── MainActivity.kt
            ├── network/USBStreamServer.kt
            └── video/HardwareDecoder.kt
```

---

## Protokol Biner (Full-Duplex TCP over `adb forward tcp:27183`)

### Mac → Android (Video Stream)
1. **Handshake Header (16 bytes, Big-Endian):**
   - `0..3`: Magic `"SIDE"` (`0x53 0x49 0x44 0x45`)
   - `4..7`: Width (`UInt32`)
   - `8..11`: Height (`UInt32`)
   - `12..15`: Codec (`1` = H.264, `2` = HEVC)
2. **Video Packet (12 bytes header + Annex-B payload):**
   - `0..3`: Frame Type (`0` = Config VPS/SPS/PPS, `1` = Keyframe/IDR, `2` = P-Frame)
   - `4..7`: Presentation Timestamp in ms (`UInt32`)
   - `8..11`: Payload Size in bytes (`UInt32`)
   - `12..`: Raw Annex-B NAL Units (`00 00 00 01`)

### Android → Mac (Touch & Keyboard Input, Fixed 16 bytes Big-Endian)
- **Touch (`"TOUC"`):**
  - `0..3`: Magic `"TOUC"` (`0x54 0x4F 0x55 0x43`)
  - `4`: Event Kind (`1` Down, `2` Drag, `3` Up, `4` RightClick, `5` Scroll, `6` Move, `7` Zoom)
  - `8..11`: `Float32` X (normalized `0..1` / scroll `dx` / zoom dir)
  - `12..15`: `Float32` Y (normalized `0..1` / scroll `dy`)
- **Keyboard (`"KEYB"`):**
  - `0..3`: Magic `"KEYB"` (`0x4B 0x45 0x59 0x42`)
  - `4`: Key Type (`1` Unicode UTF-32 codepoint, `2` Special Key / macOS shortcut)
  - `8..11`: `UInt32` codepoint / special key ID

---

## Persiapan & Cara Build

### Prasyarat
- **macOS 13.0+** (disarankan Apple Silicon) dengan Xcode Command Line Tools
- **Android SDK** & JDK 17/21
- **`adb`** (`brew install android-platform-tools`)
- **Tablet Android / Huawei (Android 8.0+ / API 26+):**
  1. Aktifkan **Developer Options** (*Settings → About tablet → ketuk Build number 7×*).
  2. Aktifkan **USB debugging**.
  3. *(Khusus Huawei)* Aktifkan **Allow ADB debugging in charge only mode**.

### 1. Build & Install Android Receiver
```bash
cd Android-Receiver
./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

### 2. Build & Jalankan macOS Sender
```bash
cd macOS-Sender
./scripts/build-app.sh release
open build/SideWire.app
```
> Script `build-app.sh` otomatis menandatangani app dengan sertifikat **Apple Development** di Keychain (jika tersedia) agar izin macOS tidak ter-reset setiap kali rebuild, serta membundel binary `adb`.

### 3. Izin macOS (Sekali Saja)
- **Screen Recording:** Diperlukan untuk menangkap layar virtual (`ScreenCaptureKit`).
- **Accessibility:** Diperlukan untuk fitur **Touch Input** & **Keyboard Virtual** (`CGEvent`).

### 4. Build & Jalankan Windows Sender (`Windows-Sender/`)
- Tersedia build otomatis **self-contained Windows x64** (sudah membundel `adb.exe` & `ffmpeg.exe`) di tab **GitHub Actions → Build Windows Sender → Artifacts (`SideWire-Windows-x64`)**.
- Atau build manual di Windows 10/11 (.NET 8 SDK):
  ```powershell
  cd Windows-Sender
  dotnet publish -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -o dist
  ```
- **Extended Virtual Display di Windows:** Untuk menambah layar kedua virtual tanpa monitor fisik tambahan (persis seperti `CGVirtualDisplay` di macOS), instal driver open-source [Virtual Display Driver (VDD)](https://github.com/VirtualDrivers/Virtual-Display-Driver) — SideWire Windows otomatis mendeteksi layar virtualnya dan menyesuaikan resolusi/orientasi Landscape/Portrait.
