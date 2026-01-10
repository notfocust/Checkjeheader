<#
.SYNOPSIS
  Automatiseringsscript voor Windows 11 upgrade op (niet-ondersteunde) hardware.

DESCRIPTION
  Dit script voert pre-checks uit, biedt optionele (gevaarlijke) bypasses
  achter expliciete toestemming, detecteert problematische drivers, en
  helpt bij het downloaden en starten van installatie-opties.

USAGE
  Start interactief: .\Windows11Upgrade.ps1
  Gevaarlijke wijzigingen (registry/drivers) vereisen de parameter -AllowUnsupported

IMPORTANT
  - Dit script kan systeemwijzigingen uitvoeren. Lees de prompts goed.
  - De gebruiker moet eerst de officiële Microsoft check/installer draaien.
  - De auteur van dit script is niet aansprakelijk voor data verlies.
#>

param(
    [switch]$AllowUnsupported, # Nodig om registry bypasses en driver removals toe te staan
    [switch]$Auto,             # Wanneer gebruikt, voert checks uit en stopt (geen install)
    [string]$ISOUrl            # Optionele ISO URL wanneer gekozen in menu
)

Set-StrictMode -Version Latest

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $logDir = 'C:\Logs'
    if (-not (Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
    $logFile = Join-Path $logDir 'W11Upgrade.log'
    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $entry = "[$timestamp] [$Level] $Message"
    Add-Content -Path $logFile -Value $entry
}

function Confirm-MicrosoftCheck {
    Write-Host "Belangrijk: voer eerst de officiële Microsoft Compatibility-check uit:" -ForegroundColor Yellow
    Write-Host "  https://www.microsoft.com/software-download/windows11" -ForegroundColor Cyan
    do {
        $resp = Read-Host "Heeft u de Microsoft check uitgevoerd en de resultaten beoordeeld? (ja/nee)"
    } while ($resp -notin @('ja','nee'))
    if ($resp -eq 'nee') {
        Write-Log "Gebruiker heeft aangegeven de Microsoft check niet te hebben uitgevoerd." "WARN"
        Write-Host "Stopscript: voer de Microsoft-check uit en start het script opnieuw." -ForegroundColor Red
        Exit 1
    }
}

function Check-DiskSpace {
    $minGB = 25
    $c = Get-PSDrive -Name C -ErrorAction SilentlyContinue
    if (-not $c) { Write-Log "C:-station niet gevonden." "ERROR"; throw "C:-station niet gevonden." }
    $freeGB = [math]::Round($c.Free / 1GB,2)
    Write-Host "Vrije ruimte op C:: $freeGB GB" -ForegroundColor Green
    Write-Log "Vrije ruimte C:: $freeGB GB"
    if ($freeGB -lt $minGB) {
        Write-Log "Onvoldoende schijfruimte: $freeGB GB (vereist $minGB GB)" "ERROR"
        throw "Er is minimaal $minGB GB vrije ruimte nodig op C:. Huidig: $freeGB GB"
    }
}

function Get-WinREPartitionInfo {
    Write-Host "Controleer WinRE-partitie en inhoud..." -ForegroundColor Cyan
    try {
        $reAgent = reagentc /info 2>&1
        Write-Host $reAgent
        Write-Log "WinRE info: $($reAgent -join ' | ')"
    } catch {
        Write-Log "Fout bij reagentc /info: $_" "ERROR"
    }
}

function List-RecoveryFonts {
    <#
    Dit geeft een lijst van lettertypen in de WinRE/Recovery-partitie.
    We verwijderen niets automatisch; gebruiker moet expliciet bevestigen.
    #>
    Write-Host "Lettertypen in recovery-partitie opsporen (indien gemount)..." -ForegroundColor Cyan
    $mounts = Get-Volume | Where-Object { $_.FileSystemLabel -match 'RECOVERY|WinRE' -or $_.DriveType -eq 'Removable' }
    if (-not $mounts) { Write-Host "Geen recovery volume gedetecteerd of niet gelabeld."; return }
    foreach ($m in $mounts) {
        $path = $m.DriveLetter + ":\Windows\Fonts"
        if (Test-Path $path) {
            $fonts = Get-ChildItem -Path $path -Filter *.ttf -ErrorAction SilentlyContinue
            if ($fonts) {
                Write-Host "Gevonden lettertypen in $path:" -ForegroundColor Yellow
                $fonts | ForEach-Object { Write-Host " - $($_.Name)" }
            } else { Write-Host "Geen TTF-lettertypen gevonden in $path." }
        } else { Write-Host "Pad bestaat niet: $path" }
    }
}

function Remove-RecoveryFont {
    param([string]$DriveLetter, [string]$FontFile)
    $path = "$DriveLetter:\Windows\Fonts\$FontFile"
    if (-not (Test-Path $path)) { Write-Log "Font niet gevonden: $path" "WARN"; return }
    $confirm = Read-Host "Verwijder $path? Typ 'VERWIJDER' om te bevestigen"
    if ($confirm -eq 'VERWIJDER') {
        try { Remove-Item -Path $path -Force; Write-Log "Verwijderd recovery-font: $path"; Write-Host "Verwijderd $path" -ForegroundColor Green }
        catch { Write-Log "Fout bij verwijderen $path: $_" "ERROR"; Write-Host "Kon niet verwijderen: $_" -ForegroundColor Red }
    } else { Write-Host "Verwijdering geannuleerd." }
}

function Apply-BypassRegistry {
    if (-not $AllowUnsupported) {
        Write-Host "Registry bypasses zijn uitgeschakeld. Gebruik -AllowUnsupported om ze toe te staan." -ForegroundColor Yellow
        Write-Log "Bypass-actie overgeslagen (AllowUnsupported niet gespecificeerd)." "WARN"
        return
    }
    Write-Host "Pas registry keys toe om upgrade checks te negeren (EXPENSIVE/GEVAARLIJK)" -ForegroundColor Yellow
    $keys = @{
        'HKLM:\SYSTEM\Setup\MoSetup' = @{ 'AllowUpgradesWithUnsupportedTPMOrCPU' = 1; 'AllowUpgradesWithUnsupportedSecureBoot' = 1 }
    }
    foreach ($k in $keys.GetEnumerator()) {
        if (-not (Test-Path $k.Key)) { New-Item -Path $k.Key -Force | Out-Null }
        foreach ($val in $k.Value.GetEnumerator()) {
            New-ItemProperty -Path $k.Key -Name $val.Key -Value $val.Value -PropertyType DWord -Force | Out-Null
            Write-Log "Geregistreerd $($val.Key)=$($val.Value) in $($k.Key)" "INFO"
        }
    }
    Write-Host "Registry bypasses toegepast." -ForegroundColor Green
}

function Detect-UnsignedMicrosoftPrinterDrivers {
    Write-Host "Zoeken naar mogelijk problematische printerdrivers (unsigned, Microsoft)..." -ForegroundColor Cyan
    Write-Log "Start detectie unsigned Microsoft drivers"
    try {
        $drivers = Get-WmiObject Win32_PnPSignedDriver -ErrorAction SilentlyContinue | Where-Object { ($_.Manufacturer -like '*Microsoft*' -or $_.Manufacturer -eq $null) -and -not $_.IsSigned }
        if (-not $drivers) { Write-Host "Geen unsigned Microsoft printerdrivers gevonden."; Write-Log "Geen unsigned drivers gevonden"; return @() }
        $drivers | Select-Object DeviceName, Manufacturer, DriverVersion, InfName | ForEach-Object {
            Write-Host " - $($_.DeviceName) ($($_.InfName))" -ForegroundColor Yellow
        }
        return $drivers
    } catch {
        Write-Log "Fout bij driverdetectie: $_" "ERROR"
        Write-Host "Detectiefout: $_" -ForegroundColor Red
        return @()
    }
}

function Remove-DriverByInf {
    param([string]$InfName)
    Write-Log "Verwijder driver via pnputil: $InfName"
    $confirm = Read-Host "Bevestig verwijdering driver $InfName door 'JA' te typen"
    if ($confirm -ne 'JA') { Write-Host "Verwijdering geannuleerd."; return }
    try {
        pnputil /delete-driver $InfName /uninstall /force | Out-Null
        Write-Log "Driver $InfName verwijderd." "INFO"
        Write-Host "Driver $InfName verwijderd." -ForegroundColor Green
    } catch {
        Write-Log "Fout bij verwijderen driver $InfName: $_" "ERROR"
        Write-Host "Kon driver niet verwijderen: $_" -ForegroundColor Red
    }
}

function Clear-CompatibilityReasons {
    Write-Host "Probeer CompatTelRunner te herstarten en compatibiliteitsredenen te resetten..." -ForegroundColor Cyan
    Write-Log "Restart CompatTelRunner en probeer compatiblity cache te verversen"
    Get-Process -Name CompatTelRunner -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Process -FilePath "C:\Windows\System32\CompatTelRunner.exe" -ArgumentList '/Run' -WindowStyle Hidden -ErrorAction SilentlyContinue
    Write-Host "CompatTelRunner herstart (indien aanwezig)." -ForegroundColor Green
}

function Download-FileWithProgress {
    param([string]$Url, [string]$OutPath)
    Write-Log "Start download: $Url -> $OutPath"
    Write-Host "Download: $Url" -ForegroundColor Cyan
    try {
        # Gebruik BITS wanneer mogelijk (stabil en resume)
        Start-BitsTransfer -Source $Url -Destination $OutPath -Description "Windows11 download" -DisplayName "W11Download" -ErrorAction Stop
        Write-Log "Download voltooid: $OutPath" "INFO"
    } catch {
        Write-Log "Fout bij download (Start-BitsTransfer): $_" "ERROR"
        Write-Host "BITS-download mislukt, probeer Invoke-WebRequest..." -ForegroundColor Yellow
        try {
            Invoke-WebRequest -Uri $Url -OutFile $OutPath -UseBasicParsing -ErrorAction Stop
            Write-Log "Download voltooid via Invoke-WebRequest: $OutPath" "INFO"
        } catch {
            Write-Log "Download mislukt: $_" "ERROR"
            throw "Kon niet downloaden: $_"
        }
    }
}

function Start-Installer {
    param([string]$Path)
    if (-not (Test-Path $Path)) { throw "Installatiebestand niet gevonden: $Path" }
    Write-Log "Start installatie: $Path"
    Write-Host "Start installer: $Path" -ForegroundColor Cyan
    Start-Process -FilePath $Path -ArgumentList '/auto upgrade' -Wait
}

function Show-Menu {
    Clear-Host
    Write-Host "Windows 11 Upgrade Helper" -ForegroundColor Cyan
    Write-Host "1) Direct Download (ISO URL opgegeven of plak een URL)"
    Write-Host "2) Installation Assistant (guide: opent Microsoft download pagina)"
    Write-Host "3) Custom Blob / Interne URL (geef URL op)"
    Write-Host "4) Alleen pre-checks"
    Write-Host "q) Afsluiten"
    $choice = Read-Host "Kies optie"
    return $choice
}

function Main {
    Write-Log "Script gestart"
    Confirm-MicrosoftCheck
    Check-DiskSpace
    Get-WinREPartitionInfo
    List-RecoveryFonts

    if ($Auto) { Write-Host "Auto mode: alleen checks uitgevoerd."; Write-Log "Auto mode: klaar"; return }

    $choice = Show-Menu
    switch ($choice) {
        '1' {
            if (-not $ISOUrl) { $ISOUrl = Read-Host "Plak de ISO-download URL of druk Enter om de Microsoft-downloadpagina te openen" }
            if (-not $ISOUrl) { Start-Process 'https://www.microsoft.com/software-download/windows11'; Write-Host "Open Microsoft downloadpagina in browser."; Write-Log "Gebruiker geopend MS downloadpagina"; return }
            $out = Join-Path $env:TEMP (Split-Path $ISOUrl -Leaf)
            Download-FileWithProgress -Url $ISOUrl -OutPath $out
            Write-Host "ISO gedownload naar $out" -ForegroundColor Green
            Write-Log "ISO gedownload: $out"
            if ((Get-Item $out).Extension -eq '.iso') {
                $mount = Mount-DiskImage -ImagePath $out -PassThru
                Start-Sleep -Seconds 2
                $drive = ($mount | Get-Volume).DriveLetter + ':'
                $setup = Join-Path $drive 'setup.exe'
                if (Test-Path $setup) { Start-Installer -Path $setup } else { Write-Host "setup.exe niet gevonden op ISO." }
                Dismount-DiskImage -ImagePath $out -ErrorAction SilentlyContinue
            }
        }
        '2' {
            Write-Host "Installatie-assistent: de pagina wordt geopend. Download en start de Assistant handmatig." -ForegroundColor Cyan
            Start-Process 'https://www.microsoft.com/software-download/windows11'
            Write-Log "Gebruiker naar Installation Assistant pagina geleid"
        }
        '3' {
            if (-not $ISOUrl) { $ISOUrl = Read-Host "Voer volledige URL van uw interne blob/server in" }
            if (-not $ISOUrl) { Write-Host "Geen URL opgegeven."; return }
            $out = Join-Path $env:TEMP (Split-Path $ISOUrl -Leaf)
            Download-FileWithProgress -Url $ISOUrl -OutPath $out
            Write-Log "Custom ISO gedownload: $out"
            if ((Get-Item $out).Extension -eq '.iso') {
                $mount = Mount-DiskImage -ImagePath $out -PassThru
                Start-Sleep -Seconds 2
                $drive = ($mount | Get-Volume).DriveLetter + ':'
                $setup = Join-Path $drive 'setup.exe'
                if (Test-Path $setup) { Start-Installer -Path $setup } else { Write-Host "setup.exe niet gevonden op ISO." }
                Dismount-DiskImage -ImagePath $out -ErrorAction SilentlyContinue
            }
        }
        '4' {
            Write-Host "Pre-checks voltooid. Zie log voor details." -ForegroundColor Green
        }
        'q' { Write-Host "Stop"; return }
        default { Write-Host "Ongeldige keuze" }
    }

    # Optionele gevaarlijke fixes
    if ($AllowUnsupported) {
        Apply-BypassRegistry
        $drivers = Detect-UnsignedMicrosoftPrinterDrivers
        if ($drivers -and $drivers.Count -gt 0) {
            foreach ($d in $drivers) {
                $do = Read-Host "Verwijder driver $($d.InfName)? (ja/nee)"
                if ($do -eq 'ja') { Remove-DriverByInf -InfName $d.InfName }
            }
        }
        Clear-CompatibilityReasons
    } else {
        Write-Host "Geen wijzigingen uitgevoerd. Gebruik -AllowUnsupported om bypasses toe te staan." -ForegroundColor Yellow
    }
    Write-Log "Script voltooid"
}

try { Main } catch { Write-Log "Fataal: $_" "ERROR"; Write-Host "Fout: $_" -ForegroundColor Red; exit 1 }
