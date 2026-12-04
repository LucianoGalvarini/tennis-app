# Starts the Tenis CV web app on http://localhost:8000
# First time: creates the virtualenv outside OneDrive (big binaries don't belong in a synced folder).
$venv = "$env:USERPROFILE\.tenis-cv\venv"
if (-not (Test-Path "$venv\Scripts\python.exe")) {
    python -m venv $venv
    & "$venv\Scripts\python.exe" -m pip install -r "$PSScriptRoot\requirements.txt"
}
Set-Location $PSScriptRoot
& "$venv\Scripts\python.exe" -m uvicorn tenis.app:app --host 127.0.0.1 --port 8000
