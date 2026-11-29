# Environment Audit, Prerequisites & Licensing

## 1. Audited Host Baseline (MacBook Air M5)

- **Machine:** MacBook Air (`Mac17,3`, `MDH74HN/A`), Apple M5 (10 cores), 16 GB RAM, 251 GiB free disk
- **OS:** macOS `27.2.1` (Build `26B131`, Darwin `27.2.0` `arm64`)
- **Homebrew:** `7.0.12` (`/opt/homebrew/bin/brew`)
- **Apple CLT:** Installed at `/Library/Developer/CommandLineTools` (`27.2.0.0.1792721180`), Swift `6.4.2`, Apple clang `21.0.0`, SDKs `MacOSX26.5.sdk` & `MacOSX27.2.sdk`
- **Android SDK:** Present at `~/Library/Android/sdk` (`platform-tools`, `build-tools/36.0.0`, `platforms/android-37.0`, `sources/android-37.0`, `emulator 37.2.12.0`, `system-images/android-37.0/google_apis_playstore/arm64-v8a`)
- **ADB:** `1.0.41` (`37.0.1-15733141`) at `/opt/homebrew/bin/adb` and `~/Library/Android/sdk/platform-tools/adb`
- **scrcpy:** `5.0.1` at `/opt/homebrew/bin/scrcpy` (`SDL 3.4.18`, `libavcodec 63.1.102`, `libusb 1.0.30`)
- **Radios:** Wi-Fi `en0` (`802.11 a/b/g/n/ac/ax/be`), Bluetooth Apple `N1`, Firewall disabled, ProtonVPN disconnected

---

## 2. Missing Dependencies & Why Each Is Needed

No packages have been installed automatically. Approve the items below before Phase 3 (macOS app) and Phase 4 (Android app):

| Dependency | Current State | Why It Is Needed | Recommended Action |
| :--- | :--- | :--- | :--- |
| **JDK 21** (Temurin / OpenJDK) | **Missing** (`/usr/bin/java` stub only) | Required to run Gradle, Kotlin compiler, `apksigner`, and Android `sdkmanager` for building the Android Companion APK. | `brew install --cask temurin@21` (or `openjdk@21` + `/Library/Java/JavaVirtualMachines` symlink) |
| **Full Xcode.app** | **Missing** (CLT only; `xcodebuild` errors) | Required for `.xcodeproj` builds, SwiftUI previews, App Sandbox, Keychain sharing, Local Network / Bonjour entitlements, and `.app` bundle signing. | Install Xcode from Mac App Store / Apple Developer, then `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` |
| **Android `cmdline-tools` + Env Vars** | **`cmdline-tools` missing; `ANDROID_HOME` unset** | Required so Gradle finds `~/Library/Android/sdk` reliably and `sdkmanager` can install matching `build-tools;37.0.0` or `platforms;android-36` as needed. | Export `ANDROID_HOME="$HOME/Library/Android/sdk"` in `~/.zshrc` and install Android `cmdline-tools;latest` (via `brew` or Android Studio) |
| **Single Canonical `adb` Path** | Both Homebrew & SDK `adb` (`37.0.1`) exist | Prevents future `adb server version doesn't match` errors if one copy updates independently. | Configure MacConnect `MirroringManager` to prefer one explicit path (defaulting to `/opt/homebrew/bin/adb` or `$ANDROID_HOME/platform-tools/adb` with version check) |

---

## 3. Dependency & Distribution Licensing

| Component | Version | License | Notes & Obligations |
| :--- | :--- | :--- | :--- |
| **scrcpy** | `5.0.1` | **Apache-2.0** | Upstream `Genymobile/scrcpy` is Apache-2.0. Requires attribution & Apache-2.0 notice if redistributed. |
| **ffmpeg** (Homebrew dep of `scrcpy`) | `9.0.2_1` | **`GPL-3.0-or-later`** | Homebrew's `ffmpeg` enables GPL components (`x264`, `x265`). **If bundled inside `MacConnect.app`**, GPL-3.0 source-availability obligations apply to the combined work — **unless** MacConnect invokes an externally installed `scrcpy` binary out-of-process (`Process()`) OR bundles an LGPL-only `ffmpeg` build (`--disable-gpl`, using Apple VideoToolbox / `dav1d` / `libvpx`). |
| **libusb** | `1.0.30` | `LGPL-2.1-or-later` | Dynamic linking / external binary avoids static LGPL issues. |
| **SDL3** | `3.4.18` | `Zlib` | Permissive; preserve copyright notice if bundled. |
| **ADB (`platform-tools`)** | `37.0.1` | Apache-2.0 (CLI) / Android SDK License | Keep external or check Google Android SDK redistribution terms before bundling `adb` directly. |
