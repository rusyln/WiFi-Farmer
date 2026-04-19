param(
  [string]$Org = "com.farmer",
  [string]$ProjectName = "farmer_viewer"
)

$ErrorActionPreference = "Stop"
Set-Location (Split-Path -Parent $PSScriptRoot)

if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
  Write-Error "Flutter SDK is not installed or not in PATH. Install Flutter, then rerun this script."
}

$needsCreate = -not (Test-Path "android\build.gradle") -and -not (Test-Path "android\build.gradle.kts")
if ($needsCreate) {
  flutter create --platforms=android --org $Org --project-name $ProjectName --overwrite .
}

flutter pub get
Write-Host "Project bootstrap complete. Run: flutter run"
