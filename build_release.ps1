$ErrorActionPreference = "Stop"

# Load VisualBasic assembly to allow sending old files to the Recycle Bin
Add-Type -AssemblyName Microsoft.VisualBasic

$pubspecPath = "pubspec.yaml"
$issPath = "installer.iss"
$isccPath = "C:\Program Files\Inno Setup 7\ISCC.exe"
$targetDir = "D:\Projects\palmvibe\site"

# 1. Read pubspec.yaml and bump patch version (e.g., 1.0.1 -> 1.0.2)
$pubspecContent = Get-Content $pubspecPath -Raw
if ($pubspecContent -match "version:\s*(\d+)\.(\d+)\.(\d+)(\+\d+)?") {
    $major = $matches[1]
    $minor = $matches[2]
    $patch = [int]$matches[3] + 1
    $build = $matches[4]

    $oldVersion = "$($matches[1]).$($matches[2]).$($matches[3])"
    $newVersion = "$major.$minor.$patch"
    $newFullVersion = "$newVersion$build"

    Write-Host "Updating version: $oldVersion -> $newVersion" -ForegroundColor Cyan

    # 2. Update pubspec.yaml
    $pubspecContent = $pubspecContent -replace "version:\s*\d+\.\d+\.\d+(\+\d+)?", "version: $newFullVersion"
    Set-Content -Path $pubspecPath -Value $pubspecContent -NoNewline

    # 3. Update #define MyAppVersion in installer.iss
    $issContent = Get-Content $issPath -Raw
    $issContent = $issContent -replace '(#define\s+MyAppVersion\s+")[^"]+(")', "`${1}$newVersion`${2}"
    Set-Content -Path $issPath -Value $issContent -NoNewline
    Write-Host "Updated installer.iss to $newVersion" -ForegroundColor Green

    # 4. Build Flutter Windows Release
    Write-Host "Building Flutter Windows release..." -ForegroundColor Cyan
    flutter build windows --release --dart-define-from-file=secrets.json

    # 5. Compile Inno Setup Installer
    if (Test-Path $isccPath) {
        Write-Host "Compiling installer with Inno Setup..." -ForegroundColor Cyan
        & $isccPath $issPath
    } else {
        Write-Error "Inno Setup compiler not found at '$isccPath'. Update `$isccPath in build_release.ps1 if installed elsewhere."
    }

    # 6. Send existing palmvibe*.exe files in D:\Projects\palmvibe\site to Recycle Bin
    if (-not (Test-Path $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }

    $oldInstallers = Get-ChildItem -Path $targetDir -Filter "palmvibe*.exe"
    foreach ($file in $oldInstallers) {
        Write-Host "Sending old installer to Recycle Bin: $($file.Name)" -ForegroundColor Yellow
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
            $file.FullName,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
        )
    }

    # 7. Move the new installer to D:\Projects\palmvibe\site
    $newExeName = "PalmVibe_Setup_v$newVersion.exe"
    $builtExePath = Join-Path "build\installer" $newExeName

    if (Test-Path $builtExePath) {
        Move-Item -Path $builtExePath -Destination $targetDir -Force
        Write-Host "Moved $newExeName to $targetDir" -ForegroundColor Green
    } else {
        Write-Error "Expected built installer at '$builtExePath', but it was not found."
    }

    # 8. Generate version.json in D:\Projects\palmvibe\site
    $versionInfo = @{
        version  = $newVersion
        filename = $newExeName
    } | ConvertTo-Json

    $jsonPath = Join-Path $targetDir "version.json"
    Set-Content -Path $jsonPath -Value $versionInfo
    Write-Host "Generated version.json ($newExeName)" -ForegroundColor Green

    Write-Host "`nAll done! Version $newVersion is ready in $targetDir" -ForegroundColor Green

} else {
    Write-Error "Could not find a valid 'version:' line in pubspec.yaml."
}
