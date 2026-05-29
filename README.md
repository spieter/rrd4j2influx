# rrd4j2influx

Migrate openHAB persistence data from the **RRD4J** service to **InfluxDB v1**.

Inspired by the bash script at <https://github.com/CWempe/rest2influxdb>.  
Data is fetched from openHAB via its REST persistence API and written to
InfluxDB using the line protocol.

---

## Requirements

- PowerShell 7+ (cross-platform) or Windows PowerShell 5.1 in **FullLanguage** mode
- openHAB 2.2+ with RRD4J persistence configured
- InfluxDB v1.x

---

## Quick start

```powershell
# Local openHAB (no auth), local InfluxDB (no auth)
.\rrd4j2influx.ps1 -ItemName "LivingRoom_Temp"

# myopenhab.org cloud with credentials, remote InfluxDB
.\rrd4j2influx.ps1 `
    -ItemName "LivingRoom_Temp", "Kitchen_Humidity" `
    -OpenHabServer "home.myopenhab.org" -OpenHabPort 80 `
    -OhCredential (Get-Credential) `
    -InfluxServer "influx.example.com" `
    -InfluxDatabase "openhab_db" `
    -InfluxCredential (Get-Credential)

# Dry run — see what would be sent without writing anything
.\rrd4j2influx.ps1 -ItemName "LivingRoom_Temp" -DryRun

# Verbose output
.\rrd4j2influx.ps1 -ItemName "LivingRoom_Temp" -Verbose
```

---

## Configuration file

Copy `rrd4j2influx.json` and fill in your server addresses.  
CLI parameters always override the config file.

```json
{
    "OpenHabServer":  "home.myopenhab.org",
    "OpenHabPort":    80,
    "ServiceId":      "rrd4j",
    "InfluxServer":   "influxdb-server",
    "InfluxPort":     8086,
    "InfluxDatabase": "openhab_db",
    "BatchSize":      500,
    "SleepSeconds":   2
}
```

Credentials are never stored in the config file — pass them via `-OhCredential` /
`-InfluxCredential` (which prompt for username + password interactively).

---

## Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-ItemName` | *(required)* | One or more openHAB item names |
| `-OpenHabServer` | `localhost` | openHAB hostname / IP |
| `-OpenHabPort` | `8080` | openHAB HTTP port |
| `-ServiceId` | `rrd4j` | openHAB persistence service ID |
| `-OhCredential` | *(none)* | Basic auth for openHAB |
| `-InfluxServer` | `localhost` | InfluxDB hostname / IP |
| `-InfluxPort` | `8086` | InfluxDB HTTP port |
| `-InfluxDatabase` | `openhab_db` | Target database |
| `-InfluxCredential` | *(none)* | Basic auth for InfluxDB |
| `-BatchSize` | `500` | Data points per write request |
| `-SleepSeconds` | `2` | Pause between batches (seconds) |
| `-ConfigFile` | `rrd4j2influx.json` | Path to JSON config |
| `-DryRun` | `false` | Print batches instead of sending |
| `-Verbose` | `false` | Show per-window HTTP URLs |

---

## How it works

RRD4J consolidates older data into progressively coarser buckets.  
To maximise the data recovered the script queries **six time windows**:

| Window | Range |
|--------|-------|
| 10 y   | 10 years ago → 1 year ago |
| 1 y    | 1 year ago → 1 month ago |
| 1 m    | 1 month ago → 1 week ago |
| 1 w    | 1 week ago → 1 day ago |
| 1 d    | 1 day ago → 8 hours ago |
| 8 h    | 8 hours ago → now |

All results are merged and written to InfluxDB as the measurement named after
the item, with a single `value` field and millisecond precision timestamps.

Switch/contact items (`ON`/`OFF`/`OPEN`/`CLOSED`) are mapped to `1`/`0`.

---

## Known limitations

- RRD compression means older data has larger gaps between points — this is
  inherent to RRD4J and cannot be avoided.
- Only InfluxDB v1 is supported (line protocol, Basic Auth).
