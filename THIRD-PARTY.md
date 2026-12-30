# Third-Party Notices and Licenses

SkyMic uses two licenses depending on the folder (see [LICENSE](LICENSE)):

- `Apps/Mac/` (and the planned `Driver/` directory): GNU General Public License v3.0 only (`GPL-3.0-only`, full text in [LICENSES/GPL-3.0-only.txt](LICENSES/GPL-3.0-only.txt) and [Apps/Mac/LICENSE](Apps/Mac/LICENSE)).
- `Apps/iPad/`, `Apps/Shared/`, `Packages/`, `Tools/`, `scripts/`, `docs/`, and top-level files: MIT License (`MIT`, full text in [LICENSES/MIT.txt](LICENSES/MIT.txt)).

This file lists open-source code adapted inside SkyMic, external binary
dependencies fetched at build time, and runtime software that is not included
in this tree today.

## 1. Sill (adapted)

- **Repository:** https://github.com/Saffsanity/sill
- **License:** Apache License, Version 2.0 (full text in [LICENSES/Apache-2.0.txt](LICENSES/Apache-2.0.txt))
- **Copyright:** Copyright 2026 Noah Saffer
- **Adapted and changed for SkyMic in:**
  - `Packages/MicLinkCore/Sources/MicLinkCore/Policy/RestartPolicy.swift`
    (adapted from `iOSClient/DeviceMicrophone.swift`, `DeviceMicrophone.Restarts`)
  - `Packages/MicAudio/Sources/MicCapture/MicrophoneCapture.swift`
    (recovery strategy adapted from `iOSClient/AudioOutput.swift`: keeping `AVAudioSession` active between unit restarts, 2-second silent-start check, and media services reset rebuild)
  - `Packages/MicAudio/Sources/MicCapture/AudioUnitRunner.swift`
    (post-start running check and minimum voice-processing ducking configuration adapted from `iOSClient/AudioOutput.swift`)

```text
Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
```

## 2. Remote Microphone (adapted)

- **Repository:** https://github.com/wherexml/remote-microphone
- **License:** MIT License
- **Copyright:** Copyright (c) 2026 Remote Microphone contributors
- **Adapted and changed for SkyMic in:**
  - `Packages/MicAudio/Sources/MicCapture/MicrophoneCapture.swift`
    (generation counter guarding stale asynchronous callbacks)
  - `Packages/MicAudio/Sources/MicCapture/AudioSessionController.swift`
    (`.playAndRecord` + `.mixWithOthers` audio session baseline)

```text
MIT License

Copyright (c) 2026 Remote Microphone contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## 3. WebRTC and LiveKitWebRTC (`webrtc-xcframework`, external binary dependency)

- **Upstream project:** https://webrtc.org/
- **Package repository:** https://github.com/livekit/webrtc-xcframework
- **Pinned version:** `150.7871.10` (declared in `Packages/MicLinkRTC/Package.swift` and verified by Swift Package Manager binary target checksum)
- **Distribution:** Fetched by Swift Package Manager at build time; not committed in this repository.
- **Licenses:**
  - Swift package wrapper: MIT License (`Copyright (c) 2021 WebRTC SDKs`)
  - Prebuilt `LiveKitWebRTC.xcframework` binary (built from WebRTC): BSD 3-Clause License (`Copyright (c) 2011, The WebRTC project authors. All rights reserved.`)

### Package wrapper license (MIT)

```text
MIT License

Copyright (c) 2021 WebRTC SDKs

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### WebRTC binary framework license (BSD 3-Clause)

```text
Copyright (c) 2011, The WebRTC project authors. All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

  * Redistributions of source code must retain the above copyright
    notice, this list of conditions and the following disclaimer.

  * Redistributions in binary form must reproduce the above copyright
    notice, this list of conditions and the following disclaimer in
    the documentation and/or other materials provided with the
    distribution.

  * Neither the name of Google nor the names of its contributors may
    be used to endorse or promote products derived from the
    distribution without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING FROM, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```

## 4. BlackHole by Existential Audio (not included today)

- **Repository:** https://github.com/ExistentialAudio/BlackHole
- **Support / Sponsor:** https://github.com/sponsors/ExistentialAudio
- **Download page:** https://existential.audio/blackhole
- **License:** GNU General Public License v3.0 (GPL-3.0; full text in [LICENSES/GPL-3.0-only.txt](LICENSES/GPL-3.0-only.txt))
- **Status:** **Not included** in this repository and **not bundled** with SkyMic today. In this tree, the Mac app opens an already-installed BlackHole 2ch device at runtime through macOS Core Audio by UID (`BlackHole2ch_UID`), and users install BlackHole 2ch separately. A virtual audio driver built from BlackHole's source under SkyMic's own device name is planned for the Mac installer, which is why `Apps/Mac/` (and the planned `Driver/` directory) are licensed under `GPL-3.0-only`.
