# links_pruefen.ps1 - prueft, ob jede Download-Adresse in manifest.json noch die festgelegte Datei liefert.
#
# Laeuft taeglich im GitHub-Lauf ".github/workflows/stack-pruefen.yml" (nach PHP und Apache), lokal mit
# Windows PowerShell 5.1 oder PowerShell 7. Aendert nie etwas an manifest.json.
#
# Jede Adresse wird ganz geladen und per SHA-256 verglichen (eine Fehlerseite mit Status 200 oder ein
# stiller Neubau unter gleichem Namen faellt sonst nicht auf). vc_redist hat keine feste Pruefsumme:
# dort genuegt eine Windows-Programmdatei.
#
# Gemeldet wird ein Paket, wenn
#   - eine Adresse endgueltig tot ist (404/410) oder eine andere Datei liefert, oder
#   - gar keine Adresse funktioniert (egal warum).
# Ist nur eine von mehreren Adressen voruebergehend gestoert (Zeitueberschreitung, 5xx), steht das nur im Bericht.
#
# -Melden: je betroffenem Paket ein Issue (GitHub schickt dafuer eine Mail); es bleibt offen und wird
#          automatisch geschlossen, sobald das Paket wieder in Ordnung ist. Braucht gh (GH_TOKEN).

param(
    [string]$ManifestPfad   = (Join-Path $PSScriptRoot "../manifest.json"),
    [string]$ArbeitsOrdner  = (Join-Path ([IO.Path]::GetTempPath()) "interlake-stack-links"),
    [string]$ErgebnisOrdner = (Join-Path ([IO.Path]::GetTempPath()) "interlake-stack-ergebnis-links"),
    [int]$Versuche          = 3,
    [int]$PauseSekunden     = 10,
    [switch]$Melden
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

. (Join-Path $PSScriptRoot "gemeinsam.ps1")

# Rueckgabe: @{ ok; endgueltig; text }
function Pruefe-Adresse([string]$Url, [string]$Sha256) {
    $ziel = Join-Path $ArbeitsOrdner "pruefling.tmp"
    $text = ""
    for ($i = 1; $i -le $Versuche; $i++) {
        try {
            Invoke-WebRequest -Uri $Url -OutFile $ziel -UseBasicParsing -TimeoutSec 300 -UserAgent $UserAgent
            if ($Sha256) {
                $ist = (Get-FileHash $ziel -Algorithm SHA256).Hash.ToLower()
                if ($ist -eq $Sha256.ToLower()) { return @{ ok = $true; endgueltig = $false; text = "ok" } }
                return @{ ok = $false; endgueltig = $true; text = "liefert eine andere Datei (SHA-256 $ist)" }
            }
            $strom = [IO.File]::OpenRead($ziel)
            try { $mz = ($strom.ReadByte() -eq 0x4D) -and ($strom.ReadByte() -eq 0x5A) } finally { $strom.Dispose() }
            if ($mz) { return @{ ok = $true; endgueltig = $false; text = "ok" } }
            return @{ ok = $false; endgueltig = $true; text = "liefert keine Windows-Programmdatei" }
        } catch {
            $text = $_.Exception.Message
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { }
            if ($status -eq 404 -or $status -eq 410) { return @{ ok = $false; endgueltig = $true; text = "nicht mehr vorhanden ($status)" } }
            if ($i -lt $Versuche) { Start-Sleep -Seconds $PauseSekunden }
        } finally {
            Remove-Item $ziel -Force -ErrorAction SilentlyContinue
        }
    }
    return @{ ok = $false; endgueltig = $false; text = "zurzeit nicht erreichbar: $text" }
}

function Gh-Aufruf([string[]]$Argumente) {
    $r = Starte-Nativ "gh" $Argumente
    if ($r.code -ne 0) { throw "gh $($Argumente[0]) $($Argumente[1]) fehlgeschlagen: $($r.text)" }
    return $r.text
}

New-Item -ItemType Directory -Force $ArbeitsOrdner, $ErgebnisOrdner | Out-Null
$Manifest = Get-Content $ManifestPfad -Raw | ConvertFrom-Json

# Alle Pakete einsammeln
$Pakete = @()
foreach ($p in $Manifest.komponenten.PSObject.Properties) {
    if ($p.Name -eq "php") {
        foreach ($r in $p.Value.reihen.PSObject.Properties) {
            $Pakete += [pscustomobject]@{ name = "PHP $($r.Name)"; version = $r.Value.build; urls = @($r.Value.urls); sha256 = $r.Value.sha256 }
        }
    } else {
        $Pakete += [pscustomobject]@{ name = $p.Name; version = $p.Value.version; urls = @($p.Value.urls); sha256 = $p.Value.sha256 }
    }
}
foreach ($p in $Pakete) {
    if (-not $p.sha256 -or $p.urls.Count -eq 0 -or -not $p.urls[0]) { throw "manifest.json: '$($p.name)' ohne urls oder sha256" }
}
$Pakete += [pscustomobject]@{ name = "vc_redist"; version = "aktuell"; urls = @($Manifest.vc_redist.url); sha256 = "" }

$md = New-Object System.Collections.Generic.List[string]
$Befunde = @()
foreach ($p in $Pakete) {
    $zeilen = @(); $gut = 0; $endgueltig = 0
    foreach ($u in $p.urls) {
        $e = Pruefe-Adresse $u $p.sha256
        if ($e.ok) { $gut++ }
        if ($e.endgueltig) { $endgueltig++ }
        Log "$($p.name) $($p.version): $($e.text) - $u"
        $zeilen += "- $($e.text): $u"
    }
    $md.Add("**$($p.name) $($p.version)**: $gut von $($p.urls.Count) Adressen in Ordnung"); $md.Add("")
    foreach ($z in $zeilen) { $md.Add($z) }
    $md.Add("")
    $Befunde += [pscustomobject]@{ name = $p.name; version = $p.version; melden = ($endgueltig -gt 0 -or $gut -eq 0); gestoert = ($gut -lt $p.urls.Count); gut = $gut; zeilen = $zeilen }
}
Schreibe-Utf8OhneBom (Join-Path $ErgebnisOrdner "bericht.md") (($md -join "`n") + "`n")
$schlecht = @($Befunde | Where-Object { $_.melden })
Log "Fertig: $($Pakete.Count) Pakete, $($schlecht.Count) zu melden."

if ($Melden) {
    $Vorspann = "Download-Adresse defekt: "
    $antwort = Gh-Aufruf @("issue", "list", "--state", "open", "--limit", "200", "--json", "number,title")
    # Erst zuweisen: 5.1 reicht ein JSON-Array sonst als ein einziges Objekt weiter
    $offen = $antwort | ConvertFrom-Json
    $offen = @($offen | Where-Object { $_.title -like "$Vorspann*" })
    foreach ($b in $Befunde) {
        $titel = "$Vorspann$($b.name)"     # ohne Version: hoechstens ein offenes Issue je Paket
        $issue = $offen | Where-Object { $_.title -eq $titel } | Select-Object -First 1
        if ($b.melden -and -not $issue) {
            $folge = "Neuinstallationen und Updates laufen weiter, eine andere Adresse funktioniert noch. Kein Zeitdruck."
            if ($b.gut -eq 0) { $folge = "**Keine Adresse funktioniert:** Neuinstallationen brechen bei diesem Paket ab. Bitte bald beheben." }
            $text = "$($b.name) $($b.version)`n`n$($b.zeilen -join "`n")`n`n$folge`n`nBeheben: ``urls`` in ``manifest.json`` anpassen oder die wartende neue Version mergen. Das Issue schliesst sich selbst, sobald alle Adressen wieder stimmen.`n`n@furrerservices"
            $datei = Join-Path $ErgebnisOrdner "issue.md"
            Schreibe-Utf8OhneBom $datei $text
            Gh-Aufruf @("issue", "create", "--title", $titel, "--body-file", $datei) | Out-Null
            Log "Issue angelegt: $titel"
        } elseif ($issue -and -not $b.gestoert) {
            Gh-Aufruf @("issue", "close", "$($issue.number)", "--comment", "Alle Adressen liefern wieder die festgelegte Datei.") | Out-Null
            Log "Issue geschlossen: $titel"
        }
    }
} elseif ($schlecht.Count -gt 0) {
    throw "Defekte Adressen: $(($schlecht | ForEach-Object { $_.name }) -join ', ')"
}
