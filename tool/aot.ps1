$ErrorActionPreference='Stop'
Push-Location "$PSScriptRoot/.."
New-Item -ItemType Directory -Force build | Out-Null
$cache="$env:FLUTTER_ROOT/bin/cache"
$engine="$cache/artifacts/engine"
& "$cache/dart-sdk/bin/dartaotruntime.exe" "$cache/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot" --sdk-root "$engine/common/flutter_patched_sdk_product/" --target=flutter --aot --tfa "-Ddart.vm.product=true" "-Ddart.vm.profile=false" "-DFLUTTER_VERSION=3.41.4" --packages .dart_tool/package_config.json --output-dill build/nas.dill package:venera/bootstrap_android.dart
if ($LASTEXITCODE) {exit 1}
& "$engine/android-arm64-release/windows-x64/gen_snapshot.exe" --deterministic --snapshot_kind=app-aot-elf --elf=build/libapp.so --strip build/nas.dill
if ($LASTEXITCODE) {exit 1}
Get-Item build/libapp.so


Pop-Location
