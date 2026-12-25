<p align="center">
  <img src="assets/logo.png" alt="KeepMicAlive — pearlescent microphone on a black tile" width="128" />
</p>

<h2 align="center">KeepMicAlive</h2>

<p align="center">
  <strong>Keep your mic awake. Keep your coding flow.</strong><br/>
  <sub>Microphone keep-alive for voice-driven vibe coding on macOS.</sub>
</p>

<p align="center">
  <strong>Support</strong><br/>
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?style=flat-square&amp;logo=apple&amp;logoColor=white" alt="Supports macOS 14 and later" /><br/>
  Apple Silicon &amp; Intel · English / 中文<br/>
  <a href="https://github.com/ababdotai/KeepMicAlive/releases/latest/download/KeepMicAlive-universal.dmg"><strong>Download for macOS</strong></a> ·
  <a href="#why">Why</a> · <a href="#how">How</a> · <a href="#what-you-get">What you get</a>
</p>

---

# Why

Vibe coding by voice? Your coding agent needs the start of your prompt, too.

With your MacBook closed and an external display connected, a Bluetooth mic may be your only practical input. After sitting idle, it can take seconds to wake—cutting off your first words. Keep it ready for your next instruction.

# How

Keeps an audio stream open on your chosen microphone. **No recordings. No uploads.**

**With whisper boost enabled:**

Mic → sampling → optional denoise & voice clarity → gain & peak control → BlackHole → dictation app

| Stage | What happens |
| --- | --- |
| Sampling | Captures small audio buffers continuously; resamples them to match BlackHole's format. |
| Adaptive denoise | Estimates background noise by frequency. Softly lowers it during pauses, with fast opening and a tail hold to help preserve quiet words. |
| Voice clarity | Cuts low rumble below 80 Hz and gently lifts the speech band around 2.2 kHz. |
| Gain & peak control | Adds +6 / +12 / +18 dB, then smoothly limits loud peaks. |
| Virtual mic output | Sends processed audio to BlackHole 2ch, which you select in your dictation app. |

All processing runs locally with macOS audio APIs and Accelerate—no AI model downloads. **Speaker separation is not implemented:** these filters cannot reliably isolate your voice from someone else's. Recognition improvements still need an A/B test.

**[Download the app](https://github.com/ababdotai/KeepMicAlive/releases/latest/download/KeepMicAlive-universal.dmg)** · macOS 14+ · Apple Silicon & Intel · No compilation needed.

Open the DMG, drag **KeepMicAlive** into **Applications**, and launch it. If upgrading from Mic KeepAlive, quit and remove the old app to avoid duplicates; settings use the same app identifier. Allow microphone access, then choose your mic and start keep-alive from the menu bar. Use the same mic in your dictation app.

**[1.5.6](https://github.com/ababdotai/KeepMicAlive/releases/tag/v1.5.6)** releases the microphone when you lock your Mac. Unlock to resume with your previous settings.

Enable **Launch at login** and/or **Restore previous keep-alive on launch** in the menu if needed. Restore applies only when keep-alive was on at the previous exit. macOS may ask you to approve the login item.

<sub>Not Apple-notarized. If macOS blocks the first launch, use System Settings → Privacy & Security → Open Anyway for this trusted download. After an upgrade, macOS may also require microphone access to be allowed again under Privacy & Security → Microphone. [Apple’s instructions](https://support.apple.com/en-us/102445). [ZIP alternative](https://github.com/ababdotai/KeepMicAlive/releases/latest/download/KeepMicAlive-universal.zip).</sub>

# What you get

- **Stay in flow:** reduce mic wake-up delays between spoken coding instructions.
- **Bluetooth-first:** use AirPods or a DJI Bluetooth mic. USB and other macOS inputs work too.
- **Frequent devices first:** remembers successful manual switches, with recent use breaking ties. Controls stay in an open panel; click outside to dismiss.
- **Readable status:** a plain mic means available; a shield means keep-alive is healthy; a plus above it means boost is running. The mic fills with the processed output level while boost is active, or the raw input level during ordinary keep-alive. An hourglass means recovery is pending, and a disconnect badge means the target mic is unavailable. No menu bar text. Turning keep-alive off also disables whisper boost, releases the mic and stops level monitoring.
- **Release updates:** version badge and update button in the header. Checks GitHub at launch and every 8 hours; a download button appears for a newer stable release. Click to download, verify, install and restart automatically. Your current audio settings resume after an update; checks and downloads do not interrupt capture.
- **Your language:** follows macOS—English or Chinese.
- **Lock-screen privacy** — Locking your Mac or putting it to sleep releases the mic and pauses BlackHole output. Once awake and unlocked, KeepMicAlive resumes only the modes that were on, with the same boost settings. No setup required.
- **Power saving (development build)** — KeepMicAlive allows macOS to sleep during capture and releases the mic when the displays sleep. After 10 minutes without keyboard or pointer activity, capture pauses unless another app is reading the boosted BlackHole input. Move the pointer or press a key to resume. Bluetooth mics may need a moment to wake.
- **Automatic recovery:** A disconnected mic temporarily falls back to a physical input, then returns when the original reconnects. A manual device choice cancels that return; Stop cancels recovery.
- **Optional startup:** launch at login and restore previous keep-alive independently. Both default off.
- **System mic switching:** change the macOS input from the menu, even during keep-alive. Normal keep-alive follows system changes and syncs automatic fallback/return. Boost switches its capture source while keeping your BlackHole system route intact.
- **Clear status:** separate system input and keep-alive device, plus live capture status. Apps pinned to a specific mic need their own input setting updated.

<sub>Bluetooth audio quality and battery life may be affected. Device results vary; DJI-specific behavior is not yet verified. This does not fix transcription or network delays.</sub>

<sub>Build from source (Xcode 26+ for icon compilation): <code>make run</code> · Test: <code>make test</code> · Package: <code>make release</code></sub>

**Try whisper boost:** install BlackHole 2ch from the panel’s download link, enable boost, then select **BlackHole 2ch** in your dictation app. Boost also enables keep-alive; stopping keep-alive turns both off. Switch dictation back to your physical mic after stopping boost. Denoise and voice clarity are optional and start off. BlackHole is installed separately. [Setup & A/B test guide / 试用说明](docs/WHISPER-BOOST.md).
