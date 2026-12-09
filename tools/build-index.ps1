# build-index.ps1 - checks every entry in islands\, community\ and plans\ and writes index.json (the list the game reads).
# community\ holds islands sent in by players (Discord): built like islands\, shown on the game's Community islands tab.
# Run from anywhere: powershell -File tools\build-index.ps1   (Windows PowerShell 5.1 or PowerShell 7)
# An entry with a problem is left out of index.json and named in the output; the script then exits with code 1.
# -commit <sha>: the commit the entries' files are in (the GitHub workflow passes it). The game downloads every file
#   from that commit's fixed address, so the list and its files always match, even while GitHub's cache is catching up.
# -check: only check the entries, write nothing (for a pull request).
# -root <folder>: a library folder elsewhere (e.g. the Desktop's TO_FRANZ, copied into the Google Drive folder as it is).
# -drive: for the library in a Google Drive folder: no download address (the game finds each file by its path there).
param([string]$commit = "", [switch]$check, [string]$root = "", [switch]$drive)
$ErrorActionPreference = "Stop"
if (-not $root) { $root = Split-Path -Parent $PSScriptRoot }
$maxIcon = 200KB; $maxPicture = 500KB; $maxEntry = 50MB
$entries = @(); $problems = @()

function Sha256([string]$path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($path)
    try { ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Close() }
}
# An island's monsters, for the "Difficulty:" label in the game's library list (index.json "monsters", island entries).
# Counted as the mod's IslandDifficulty.cs does - keep the two alike: every Creature_<kind> spawn point except the animals
# to catch, the harmless ones and the harmless sea life counts its creature.count (a range "2..3" its highest number,
# 1..8), plus the animals a boss calls (boss.summon, 0..6); one made harmless (creature.damage 0) counts none.
# -1 when the file can't be read.
$harmless = @("Chicken", "Goat", "Llama", "Puffin", "ButlerBot", "Turtle", "Dolphin", "Stingray", "Whale", "BirdPack")
function PropNumber($props, [string]$key, [int]$fallback) {
    if ($null -eq $props -or -not $props.ContainsKey($key) -or -not $props[$key]) { return $fallback }
    $v = [string]$props[$key]; $dots = $v.LastIndexOf(".."); if ($dots -ge 0) { $v = $v.Substring($dots + 2) }
    $f = 0.0
    if ([double]::TryParse($v.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$f)) { return [int][Math]::Ceiling($f) }
    return $fallback
}
function ReadProps($r) {
    $n = $r.ReadInt32(); if ($n -lt 0 -or $n -gt 10000) { throw "bad property count" }
    $p = @{}; for ($k = 0; $k -lt $n; $k++) { $key = $r.ReadString(); $p[$key] = $r.ReadString() }
    return $p
}
function Monsters([string]$path) {
    $fs = [IO.File]::OpenRead($path)
    try {
        $head = New-Object IO.BinaryReader($fs)
        if ($head.ReadUInt32() -ne 0x4C534943) { return -1 }   # "CISL"
        $version = $head.ReadInt32()
        [void]$fs.ReadByte(); [void]$fs.ReadByte()             # (the zlib header before the deflate data)
        $r = New-Object IO.BinaryReader((New-Object IO.Compression.DeflateStream($fs, [IO.Compression.CompressionMode]::Decompress)), [Text.Encoding]::UTF8)
        [void]$r.ReadString(); [void]$r.ReadBytes(16)          # name, water level, terrain size
        $res = $r.ReadInt32(); [void]$r.ReadBytes(2 * $res * $res)
        $count = $r.ReadInt32(); $names = New-Object string[] $count
        for ($i = 0; $i -lt $count; $i++) { $names[$i] = $r.ReadString(); [void]$r.ReadBytes(36) }
        if ($version -ge 4) {
            if ($r.ReadBoolean()) { $ares = $r.ReadInt32(); $layers = $r.ReadInt32(); [void]$r.ReadBytes($layers * $ares * $ares); if ($r.ReadBoolean()) { [void]$r.ReadBytes($ares * $ares) } }
            [void]$r.ReadSingle(); [void]$r.ReadString()       # elevation, style
            [void](ReadProps $r)
            $props = @{}; $with = $r.ReadInt32()
            for ($n = 0; $n -lt $with; $n++) { $i = $r.ReadInt32(); $props[$i] = ReadProps $r }
        } else { $props = @{} }                                # (older files have no creature settings: each spawn point is one)
        $total = 0
        for ($i = 0; $i -lt $count; $i++) {
            if (-not $names[$i].StartsWith("Creature_")) { continue }
            $kind = $names[$i].Substring(9)
            if ($kind.Length -eq 0 -or $harmless -contains $kind -or $kind.StartsWith("NPC_")) { continue }
            $p = $props[$i]
            if ($null -ne $p -and (PropNumber $p "creature.damage" 1) -le 0) { continue }
            $total += [Math]::Max(1, [Math]::Min(8, (PropNumber $p "creature.count" 1))) + [Math]::Max(0, [Math]::Min(6, (PropNumber $p "boss.summon" 0)))
        }
        return $total
    } catch { return -1 } finally { $fs.Close() }
}
function Updated([string]$dir, [string]$fallback) {
    try { $d = (& git -C $root log -1 --format=%cs -- $dir 2>$null); if ($d) { return "$d".Trim() } } catch { }
    return $fallback
}

$seen = @{}
foreach ($spot in @(@("island", "islands"), @("island", "community"), @("plan", "plans"))) {
    $kind = $spot[0]; $sub = $spot[1]
    $folder = Join-Path $root $sub
    if (-not (Test-Path $folder)) { continue }
    foreach ($dir in Get-ChildItem $folder -Directory | Sort-Object Name) {
        $id = $dir.Name; $bad = @()
        if ($id -notmatch '^[a-z0-9][a-z0-9-]*$') { $bad += "the folder name must be lower case letters, digits and -" }
        $infoPath = Join-Path $dir.FullName "info.json"
        if (-not (Test-Path $infoPath)) { $problems += "$kind $id : no info.json"; continue }
        try { $info = Get-Content $infoPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $problems += "$kind $id : info.json is not valid JSON ($($_.Exception.Message))"; continue }

        foreach ($f in @("kind", "title", "author", "version", "summary", "icon")) { if (-not $info.$f) { $bad += "info.json has no '$f'" } }
        if ($info.kind -and $info.kind -ne $kind) { $bad += "kind is '$($info.kind)' but the entry is in $sub\" }
        $named = @($info.icon) + @($info.pictures | Where-Object { $_ })
        if ($kind -eq "plan") { if (-not $info.plan) { $bad += "info.json has no 'plan'" } else { $named += $info.plan } }
        foreach ($n in $named) { if (-not (Test-Path (Join-Path $dir.FullName $n))) { $bad += "'$n' is named in info.json but not in the folder" } }
        if ($info.icon -and (Test-Path (Join-Path $dir.FullName $info.icon)) -and (Get-Item (Join-Path $dir.FullName $info.icon)).Length -gt $maxIcon) { $bad += "the icon is over 200 KB" }
        foreach ($p in @($info.pictures | Where-Object { $_ })) { $pp = Join-Path $dir.FullName $p; if ((Test-Path $pp) -and (Get-Item $pp).Length -gt $maxPicture) { $bad += "'$p' is over 500 KB" } }

        $islands = @(Get-ChildItem $dir.FullName -Filter *.island)
        if ($islands.Count -eq 0) { $bad += "no .island file" }
        foreach ($i in $islands) {
            $head = New-Object byte[] 4; $fs = [IO.File]::OpenRead($i.FullName); try { [void]$fs.Read($head, 0, 4) } finally { $fs.Close() }
            if ([Text.Encoding]::ASCII.GetString($head) -ne "CISL") { $bad += "'$($i.Name)' is not an island file" }
        }
        if ($kind -eq "island" -and $islands.Count -gt 1) { $bad += "an island entry holds one .island file" }
        if ($kind -eq "plan" -and $info.plan -and (Test-Path (Join-Path $dir.FullName $info.plan))) {
            # every island the plan names must be in the folder (type: rules need none - the mod makes those islands)
            $names = @()
            foreach ($line in Get-Content (Join-Path $dir.FullName $info.plan) -Encoding UTF8) {
                if ($line -match '^\s*rule\s*=\s*[^|]*\|\s*island:([^|]+)\|') { $names += $Matches[1].Trim() }
                elseif ($line -match '^\s*rule\s*=\s*[^|]*\|\s*oneof:([^|]+)\|') { $names += ($Matches[1] -split ',' | ForEach-Object { $_.Trim() }) }
            }
            foreach ($n in $names | Sort-Object -Unique) { if (-not (Test-Path (Join-Path $dir.FullName ($n + ".island")))) { $bad += "the plan names island '$n' but '$n.island' is not in the folder" } }
        }

        # (names the game can download and store: no # % ? - they break a web address - and nothing Windows refuses)
        foreach ($f in Get-ChildItem $dir.FullName -File) {
            if ($f.Name -match '[#%?:*"<>|\\/]' -or $f.Name.StartsWith('.') -or $f.Name -match '^(CON|PRN|AUX|NUL|COM\d|LPT\d)\.') { $bad += "the file name '$($f.Name)' can't be downloaded by the game (no # % ? : * `" < > |)" }
        }
        $files = @(); $size = 0
        foreach ($f in Get-ChildItem $dir.FullName -File | Where-Object { $_.Name -ne "info.json" } | Sort-Object Name) {
            $files += [ordered]@{ name = $f.Name; size = $f.Length; sha256 = (Sha256 $f.FullName) }; $size += $f.Length
        }
        if ($size -gt $maxEntry) { $bad += "the entry is over 50 MB" }
        if ($bad.Count) { $problems += ($bad | ForEach-Object { "$kind $id : $_" }); continue }

        if ($seen.ContainsKey($id)) { $problems += "$kind $id : the id is also used in $($seen[$id])\ - every entry needs its own id"; continue }
        $seen[$id] = $sub
        $e = [ordered]@{ id = $id; path = ($sub + "/" + $id) }
        foreach ($p in $info.PSObject.Properties) { $e[$p.Name] = $p.Value }
        $e.islands = $islands.Count; $e.size = $size; $e.updated = (Updated $dir.FullName $info.created)
        if ($kind -eq "island") { $m = Monsters $islands[0].FullName; if ($m -ge 0) { $e.monsters = $m } }
        $e.files = $files
        $entries += [pscustomobject]$e
    }
}

$sorted = @($entries | Sort-Object @{ Expression = { [bool]$_.featured }; Descending = $true }, @{ Expression = { $_.updated }; Descending = $true }, title)
$index = [ordered]@{
    format = 1
    library = "Custom Islands library"
    # (files: <download><path>/<name>; with a commit, from that commit - never changes; without, from main)
    download = $(if ($drive) { "" } else { "https://raw.githubusercontent.com/SwedenJohansson/CustomIslands-Library/" + $(if ($commit) { $commit } else { "main" }) + "/" })
    commit = $commit
    entries = $sorted
}
if ($check) { "Checked: $($sorted.Count) good entr$(if ($sorted.Count -eq 1) { 'y' } else { 'ies' })" }
else {
    $json = $index | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText((Join-Path $root "index.json"), $json + "`n", (New-Object Text.UTF8Encoding $false))
    "index.json: $($sorted.Count) entr$(if ($sorted.Count -eq 1) { 'y' } else { 'ies' })" + $(if ($commit) { " (files from commit $commit)" } else { "" })
}
if ($problems.Count) { "Left out:"; $problems | ForEach-Object { "  $_" }; exit 1 }
# (said outright: the last git log - on a folder outside git, as -drive on the Drive copy - left $LASTEXITCODE at -1,
# and a caller running the script with -Command or & saw exit code 255 after a good run)
exit 0
