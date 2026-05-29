<#
.SYNOPSIS
    Migrate openHAB RRD4J persistence data to InfluxDB v1.

.DESCRIPTION
    Fetches historical data for one or more openHAB items via the REST
    persistence API and imports it into InfluxDB using the line protocol.

    Settings can be supplied as parameters, loaded from a JSON config file
    (rrd4j2influx.json next to this script), or both — CLI parameters always
    win over the config file.

.PARAMETER ItemName
    One or more openHAB item names to migrate. Mandatory.

.PARAMETER OpenHabServer
    Hostname or IP of the openHAB server (default: localhost).

.PARAMETER OpenHabPort
    HTTP port of the openHAB server (default: 8080).

.PARAMETER ServiceId
    openHAB persistence service identifier (default: rrd4j).

.PARAMETER OhCredential
    PSCredential for openHAB Basic Auth. Omit for unauthenticated access.

.PARAMETER InfluxServer
    Hostname or IP of the InfluxDB v1 server (default: localhost).

.PARAMETER InfluxPort
    HTTP port of the InfluxDB server (default: 8086).

.PARAMETER InfluxDatabase
    Target InfluxDB database name (default: openhab_db).

.PARAMETER InfluxCredential
    PSCredential for InfluxDB Basic Auth. Omit for unauthenticated access.

.PARAMETER BatchSize
    Number of data points per InfluxDB write request (default: 500).

.PARAMETER SleepSeconds
    Seconds to pause between InfluxDB batches (default: 2).

.PARAMETER ConfigFile
    Path to a JSON config file. Defaults to rrd4j2influx.json next to this script.

.PARAMETER DryRun
    Print what would be sent to InfluxDB without actually writing.

.EXAMPLE
    .\rrd4j2influx.ps1 -ItemName "LivingRoom_Temp"

.EXAMPLE
    .\rrd4j2influx.ps1 -ItemName "LivingRoom_Temp","Kitchen_Humidity" `
        -OpenHabServer "home.myopenhab.org" -OpenHabPort 80 `
        -OhCredential (Get-Credential) `
        -InfluxServer "influx.local" -InfluxDatabase "openhab_db" `
        -InfluxCredential (Get-Credential)
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string[]] $ItemName,

    [string]   $OpenHabServer,
    [int]      $OpenHabPort,
    [string]   $ServiceId,
    [System.Management.Automation.PSCredential] $OhCredential,

    [string]   $InfluxServer,
    [int]      $InfluxPort,
    [string]   $InfluxDatabase,
    [System.Management.Automation.PSCredential] $InfluxCredential,

    [int]      $BatchSize,
    [int]      $SleepSeconds,

    [string]   $ConfigFile = (Join-Path $PSScriptRoot "rrd4j2influx.json"),

    [switch]   $DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ── Language mode guard ────────────────────────────────────────────────────────
if ($ExecutionContext.SessionState.LanguageMode -ne "FullLanguage") {
    Write-Error "PowerShell LanguageMode '$($ExecutionContext.SessionState.LanguageMode)' is not supported. Requires FullLanguage."
    exit 1
}

# ── Load config file (optional) ───────────────────────────────────────────────
$cfg = @{}
if (Test-Path $ConfigFile) {
    Write-Verbose "Loading config from $ConfigFile"
    $cfg = Get-Content $ConfigFile -Raw | ConvertFrom-Json -AsHashtable
}

function Resolve-Setting {
    param([string]$Name, $Default)
    # CLI param wins, then config file, then built-in default
    $cliVal = (Get-Variable -Name $Name -Scope 1 -ErrorAction SilentlyContinue)?.Value
    if ($null -ne $cliVal -and $cliVal -ne 0 -and $cliVal -ne "") { return $cliVal }
    if ($cfg.ContainsKey($Name)) { return $cfg[$Name] }
    return $Default
}

$openHabServer  = Resolve-Setting "OpenHabServer"  "localhost"
$openHabPort    = Resolve-Setting "OpenHabPort"    8080
$serviceId      = Resolve-Setting "ServiceId"      "rrd4j"
$influxServer   = Resolve-Setting "InfluxServer"   "localhost"
$influxPort     = Resolve-Setting "InfluxPort"     8086
$influxDatabase = Resolve-Setting "InfluxDatabase" "openhab_db"
$batchSize      = Resolve-Setting "BatchSize"      500
$sleepSeconds   = Resolve-Setting "SleepSeconds"   2

# Build InfluxDB auth header (optional)
$influxHeaders = @{}
if ($InfluxCredential) {
    $plain = "$($InfluxCredential.UserName):$($InfluxCredential.GetNetworkCredential().Password)"
    $influxHeaders["Authorization"] = "Basic " + [Convert]::ToBase64String(
        [Text.Encoding]::ASCII.GetBytes($plain))
}

$influxUri = "http://${influxServer}:${influxPort}/write?db=${influxDatabase}&precision=ms"

# ── Time-window boundaries ─────────────────────────────────────────────────────
# RRD consolidates older data into increasingly coarse buckets, so we query
# progressively finer windows from oldest to newest.
function Get-TimeWindows {
    $now = Get-Date
    return @(
        @{ Start = ($now.AddYears(-10));                           End = ($now.AddMonths(-12).AddDays(-28)) }
        @{ Start = ($now.AddMonths(-12).AddDays(-28));             End = ($now.AddDays(-29)) }
        @{ Start = ($now.AddDays(-29));                            End = ($now.AddDays(-6).AddHours(-23).AddMinutes(-29)) }
        @{ Start = ($now.AddDays(-6).AddHours(-23).AddMinutes(-29)); End = ($now.AddHours(-23).AddMinutes(-29)) }
        @{ Start = ($now.AddHours(-23).AddMinutes(-29));           End = ($now.AddHours(-8).AddMinutes(-59)) }
        @{ Start = ($now.AddHours(-8).AddMinutes(-59));            End = $now }
    )
}

# ── Fetch one time window from openHAB ────────────────────────────────────────
function Get-PersistenceWindow {
    param(
        [string] $ItemName,
        [string] $BaseUrl,
        [datetime] $Start,
        [datetime] $End,
        [System.Management.Automation.PSCredential] $Credential
    )
    $startStr = $Start | Get-Date -Format "s"
    $endStr   = $End   | Get-Date -Format "s"
    $url = "${BaseUrl}&starttime=${startStr}&endtime=${endStr}"

    Write-Verbose "  GET $url"

    $params = @{ Uri = $url; Method = "Get"; ErrorAction = "Stop" }
    if ($Credential) {
        $params["Credential"] = $Credential
        $params["Authentication"] = "Basic"
        # AllowUnencryptedAuthentication needed for plain http targets
        $params["AllowUnencryptedAuthentication"] = $true
    }

    try {
        $response = Invoke-RestMethod @params
    }
    catch {
        Write-Warning "  Failed to fetch window [$startStr – $endStr]: $_"
        return $null
    }

    if ($response.name -ne $ItemName) {
        Write-Warning "  Response item name '$($response.name)' does not match '$ItemName'. Skipping window."
        return $null
    }

    return $response.data
}

# ── Normalise openHAB state value ─────────────────────────────────────────────
function ConvertTo-NumericState {
    param([string] $State)
    switch ($State) {
        "ON"     { return "1" }
        "OFF"    { return "0" }
        "OPEN"   { return "1" }
        "CLOSED" { return "0" }
        default  { return $State }
    }
}

# ── Write one batch to InfluxDB ────────────────────────────────────────────────
function Send-InfluxBatch {
    param([string] $Body)
    if ($DryRun) {
        Write-Host "[DryRun] Would POST $($Body.Split("`n").Count) lines to $influxUri"
        return
    }
    Invoke-RestMethod -Method Post -Uri $influxUri -Headers $influxHeaders -Body $Body -ErrorAction Stop
}

# ── Per-item migration ─────────────────────────────────────────────────────────
function Import-Item {
    param([string] $Item)

    Write-Host ""
    Write-Host "=== Migrating item: $Item ==="

    $baseUrl = "http://${openHabServer}:${openHabPort}/rest/persistence/items/${Item}?serviceId=${serviceId}"
    $windows = Get-TimeWindows

    # Collect all data points into a List for O(1) appending
    $points = [System.Collections.Generic.List[pscustomobject]]::new()

    $w = 0
    foreach ($window in $windows) {
        $w++
        Write-Verbose "  Window $w/6: $($window.Start | Get-Date -Format s) → $($window.End | Get-Date -Format s)"
        $data = Get-PersistenceWindow -ItemName $Item -BaseUrl $baseUrl `
                    -Start $window.Start -End $window.End -Credential $OhCredential
        if ($data) {
            foreach ($pt in $data) {
                $points.Add([pscustomobject]@{ time = $pt.time; state = $pt.state })
            }
        }
    }

    if ($points.Count -eq 0) {
        Write-Warning "No data retrieved for item '$Item'. Skipping."
        return
    }

    Write-Host "  Total data points: $($points.Count)"

    # Write to InfluxDB in batches
    $batch  = [System.Text.StringBuilder]::new()
    $lineNo = 0
    $sent   = 0

    foreach ($pt in $points) {
        $val = ConvertTo-NumericState $pt.state
        $null = $batch.AppendLine("$Item value=$val $($pt.time)")
        $lineNo++

        if ($lineNo -ge $batchSize) {
            Write-Progress -Activity "Importing $Item" -Status "Sent $sent / $($points.Count)" `
                           -PercentComplete ([int]($sent / $points.Count * 100))
            try {
                Send-InfluxBatch $batch.ToString()
            }
            catch {
                Write-Warning "  Batch write failed: $_"
            }
            $sent  += $lineNo
            $lineNo = 0
            $batch.Clear() | Out-Null
            if ($SleepSeconds -gt 0) { Start-Sleep -Seconds $sleepSeconds }
        }
    }

    # Flush the remaining points
    if ($lineNo -gt 0) {
        try {
            Send-InfluxBatch $batch.ToString()
        }
        catch {
            Write-Warning "  Final batch write failed: $_"
        }
        $sent += $lineNo
    }

    Write-Progress -Activity "Importing $Item" -Completed
    Write-Host "  Done. Imported $sent points."
}

# ── Main ───────────────────────────────────────────────────────────────────────
foreach ($item in $ItemName) {
    Import-Item -Item $item
}

Write-Host ""
Write-Host "Migration complete."
