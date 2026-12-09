param([Parameter(Mandatory)][string]$Keystore)
$ErrorActionPreference = 'Stop'
if (!$env:ANVIL_ANDROID_PASSWORD) { throw 'Set ANVIL_ANDROID_PASSWORD first.' }
$signer = Join-Path $env:ANDROID_HOME 'build-tools/36.0.0/apksigner.bat'
$apk = 'dist/anvil-companion.apk'
New-Item -ItemType Directory -Force dist | Out-Null
& $signer sign --v4-signing-enabled false --ks $Keystore --ks-key-alias anvil-companion --ks-pass env:ANVIL_ANDROID_PASSWORD --out $apk android/app/build/outputs/apk/release/app-release-unsigned.apk
if ($LASTEXITCODE) { throw 'Could not sign the Companion APK.' }
& $signer verify --verbose --print-certs $apk
if ($LASTEXITCODE) { throw 'Invalid Companion APK signature.' }
