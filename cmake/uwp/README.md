# LMMS for Xbox (UWP)

`.github/workflows/build.yml` builds LMMS as an x64 UWP app (Qt 5.15 UWP kit, MSVC, vcpkg `x64-uwp`)
and uploads `LMMS-Xbox-x64` containing:

* `LMMS-Xbox-x64.appx` / `.msix` - signed package
* `Microsoft.VCLibs.x64.14.00.appx` - C++ runtime framework (install as a dependency)
* `LMMS-Dev-Certificate.cer` - public part of the signing certificate
* `INSTALL-ON-XBOX.txt` - Device Portal steps

Disabled on UWP (cannot work in the sandbox): VST, ZynAddSubFx, Carla, JACK, SDL, WinMM MIDI, LV2, SoundFont2 player,
STK, GIG. LADSPA plugin bundles can be switched off in the workflow with `-DWANT_CALF=OFF` etc.

Optional secrets for a stable signing identity: `UWP_SIGNING_PFX_BASE64`, `UWP_SIGNING_PFX_PASSWORD`
(certificate subject must equal `CN=LMMS Dev`, or change `-Publisher` in `package.ps1`).

## Troubleshooting a launch that returns straight to the home screen

* `package.ps1` fails the build if any packaged binary imports a DLL that is neither packaged nor provided
  by the OS/VCLibs (for example Qt's ANGLE DLLs `libEGL.dll` / `libGLESv2.dll`, which `qwinrt.dll` needs).
  `dependency-report.txt` and `PACKAGE-CONTENTS.txt` are uploaded as the `LMMS-Xbox-diagnostics` artifact,
  even when packaging fails.
* The app writes `lmms-uwp.log` (with `QT_DEBUG_PLUGINS` output) to its LocalState folder. If the app starts and
  closes, read that file first.
* The settings file and the LMMS working directory live in LocalState on UWP (no Documents library on Xbox).
