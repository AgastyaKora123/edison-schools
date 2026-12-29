<#
.SYNOPSIS
    Is the information file that was just collected fit to publish?

.DESCRIPTION
    Run-Tests.ps1 asks whether the app still answers correctly, and asks it of
    a fixed copy of the information (tests/frozen-pack.json), because its
    questions name dates. The district's feed drops each day once it has
    passed, so the same questions put to a fresh collection fail a little more
    every month without anything being wrong.

    This asks the other half: did the collection come back whole? It compares
    the new file with the one parents have now, and puts questions about the
    new file's own dates to the engine. Nothing here depends on the date it
    is run.

    Exit code 0 = fit to publish, 1 = not.

.PARAMETER New
    The file just collected.
.PARAMETER Old
    The one in use now: data/pack.js, or a plain .json copy.
#>
[CmdletBinding()]
param(
    [string] $New,
    [string] $Old,
    [string] $Rules,
    [string] $Printed,
    [datetime] $Today = (Get-Date)
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = Split-Path -Parent $Here
. "$Root\engine\Answer-Query.ps1"

if (-not $New)   { $New   = Join-Path $Root 'dist\knowledge-pack.json' }
if (-not $Old)   { $Old   = Join-Path (Split-Path -Parent $Root) 'data\pack.js' }
if (-not $Rules) { $Rules = Join-Path $Root 'ingest\rules\intents.json' }

Add-Type -AssemblyName System.Web.Extensions
$ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$ser.MaxJsonLength = [int]::MaxValue
$ser.RecursionLimit = 2000

function Read-Pack {
    <# A .json file, or the same thing dressed as a script for the website. #>
    param([string] $Path)
    $t = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path)
    $i = $t.IndexOf('{')
    return $ser.DeserializeObject($t.Substring($i).TrimEnd().TrimEnd(';'))
}

if (-not $Printed) { $Printed = Join-Path $Root 'ingest\rules\calendar-corrections.json' }
. "$Root\ingest\lib\Pack.ps1"          # $OpenDay, what counts as "schools open"

$pack  = Read-Pack $New
$was   = Read-Pack $Old
$rulesObj = Import-Rules -Path (Resolve-Path -LiteralPath $Rules).Path
$today = $Today.Date
$key   = $today.ToString('yyyy-MM-dd')

$script:bad = 0
$script:checked = 0
function Expect {
    param([bool] $Ok, [string] $Problem)
    $script:checked++
    if (-not $Ok) { $script:bad++; Write-Host ("BAD   " + $Problem) -ForegroundColor Red }
}

# ---------------------------------------------------------------- schools

$ids = @(DA $pack 'schools' | ForEach-Object { [string](D $_ 'id') })
foreach ($s in (DA $was 'schools')) {
    Expect ($ids -contains [string](D $s 'id')) ("{0} is no longer in the list of schools" -f [string](D $s 'name'))
}

# ---------------------------------------------------------------- hours

foreach ($lvl in @('elementary', 'middle', 'high')) {
    foreach ($which in @('regular', 'early', 'delayed')) {
        $ok = $false
        foreach ($b in (DA $pack 'bells')) {
            if ([string](D $b 'level') -ne $lvl) { continue }
            $a = [string](D (D $b $which) 'start'); $z = [string](D (D $b $which) 'end')
            if ($a -match '^\d\d:\d\d$' -and $z -match '^\d\d:\d\d$' -and [string]::CompareOrdinal($a, $z) -lt 0) { $ok = $true }
        }
        Expect $ok "no $which hours for $lvl schools"
    }
}

# ---------------------------------------------------------------- phones, pages

$phoneOf = @{}
foreach ($c in (DA $pack 'contacts')) { $phoneOf[[string](D $c 'schoolId')] = [string](D $c 'phone') }
$had = 0; $kept = 0
foreach ($c in (DA $was 'contacts')) {
    if (-not [string](D $c 'phone')) { continue }
    $had++
    if ([string]$phoneOf[[string](D $c 'schoolId')] -match '^\d{3}-\d{3}-\d{4}$') { $kept++ }
}
Expect ($kept -ge [math]::Ceiling($had * 0.9)) "only $kept of $had schools still have an office number"

$pages = @(DA $pack 'facts').Count; $pagesWere = @(DA $was 'facts').Count
Expect ($pages -ge $pagesWere * 0.7) "only $pages pages collected, against $pagesWere last time"

# ---------------------------------------------------------------- calendar

$kinds = @($script:ScheduleKinds) + @('check', 'event')
$wrong = 0
foreach ($e in (DA $pack 'calendar')) {
    $s = Parse-PackDate ([string](D $e 'date')); $z = Parse-PackDate ([string](D $e 'endDate'))
    $scope = [string](D $e 'scope')
    if (-not $s -or -not $z -or $z -lt $s -or $kinds -notcontains [string](D $e 'kind') -or
        ($scope -ne 'district' -and -not @(DA $e 'schoolIds').Count) -or -not [string](D $e 'title')) { $wrong++ }
}
Expect ($wrong -eq 0) "$wrong calendar entries cannot be read"

function Get-DistrictDays {
    <# Days still ahead that change the school day for everyone. #>
    param($P, [switch] $FeedOnly)
    return @(DA $P 'calendar' | Where-Object {
        [string](D $_ 'scope') -eq 'district' -and
        @('closed', 'break', 'no_school_students', 'early_dismissal', 'single_session', 'delayed_opening') -contains [string](D $_ 'kind') -and
        [string]::CompareOrdinal([string](D $_ 'date'), $key) -gt 0 -and
        (-not $FeedOnly -or -not (D $_ 'printed')) })
}
$fromFeed = @(Get-DistrictDays $pack -FeedOnly)

# Between September and April the district always has several days off ahead.
# None means its calendar did not arrive, and without it every weekday would
# be answered "yes, open".
$fewest = if ($today.Month -ge 9 -or $today.Month -le 4) { 3 } elseif ($today.Month -eq 5) { 1 } else { 0 }
Expect ($fromFeed.Count -ge $fewest) ("the district's feed has only {0} days off or early dismissals ahead" -f $fromFeed.Count)

# A day off can move or be dropped. Half of them going at once is a bad read.
$now = @{}
foreach ($e in (Get-DistrictDays $pack)) { $now[[string](D $e 'date')] = $true }
$ahead = @(Get-DistrictDays $was)
# One that is still there as something to check has not disappeared.
$unsure = @(DA $pack 'calendar' | Where-Object { [string](D $_ 'scope') -eq 'district' -and [string](D $_ 'kind') -eq 'check' })
$gone = @($ahead | Where-Object { -not $now.ContainsKey([string](D $_ 'date')) } | Where-Object {
    $on = [string](D $_ 'date')
    -not @($unsure | Where-Object { [string]::CompareOrdinal([string](D $_ 'date'), $on) -le 0 -and [string]::CompareOrdinal([string](D $_ 'endDate'), $on) -ge 0 }).Count })
foreach ($e in $gone) { Write-Host ("note  no longer listed: {0} {1}" -f [string](D $e 'date'), [string](D $e 'title')) -ForegroundColor Yellow }
# With one or two left, in June, moving one is moving half of them.
Expect ($gone.Count * 2 -le $ahead.Count -or $ahead.Count -le 2) ("{0} of the {1} days off ahead have disappeared" -f $gone.Count, $ahead.Count)

# Every day off or early day on the district's own printed calendar has to have
# come through, each day of a break on its own. The feed may say otherwise
# about a day, but it has to say it.
$official = if (Test-Path $Printed) { Import-KnowledgePack -Path $Printed } else { $null }
if ($official -and [string](D (D $pack 'district') 'orgId') -eq '20425' -and [string]::CompareOrdinal($key, [string](D $official 'until')) -le 0) {
    foreach ($d in (DA $official 'days')) {
        $kind = [string](D $d 'kind'); $levels = @(DA $d 'levels')
        if ($kind -in @('first_day', 'last_day')) { continue }
        $z = [string](D $d 'endDate'); if (-not $z) { $z = [string](D $d 'date') }
        $who = @($null)
        if ($levels.Count) { $who = @(DA $pack 'schools' | Where-Object { $levels -contains [string](D $_ 'level') }) }
        for ($day = Parse-PackDate ([string](D $d 'date')); $day -le (Parse-PackDate $z); $day = $day.AddDays(1)) {
            if ([int]$day.DayOfWeek -in @(0, 6)) { continue }
            foreach ($s in $who) {
                if ((Get-CalendarDayKind -Pack $pack -Date $day -School $s).Kind -ne 'regular') { $script:checked++; continue }
                $said = @(Get-CalendarOn -Pack $pack -Date $day -School $s | Where-Object { [string](D $_ 'title') -match $script:OpenDay }).Count
                Expect ($said -gt 0) ("{0} is '{1}' on the printed calendar and a normal day here{2}" -f $day.ToString('yyyy-MM-dd'), [string](D $d 'title'),
                                      $(if ($s) { ' for ' + [string](D $s 'name') } else { '' }))
            }
        }
    }
}

# ---------------------------------------------------------------- answers

function Ask {
    param([string] $Q, [string] $SchoolId = '')
    try { return Invoke-Query -Pack $pack -Rules $rulesObj -Query $Q -Today $today -DefaultSchoolId $SchoolId }
    catch { return [pscustomobject]@{ answer = "THREW: $($_.Exception.Message)" } }
}
foreach ($q in @('is there school tomorrow', 'what time does school start', 'when is the last day of school', 'list early dismissals',
                 'when do we go back to school', 'when is the next board meeting', 'what is happening next week', 'how do i report an absence')) {
    $a = [string](Ask $q).answer
    Expect ($a -and -not $a.StartsWith('THREW')) "'$q' got '$a'"
}
foreach ($e in (Get-DistrictDays $pack)) {
    $d = Parse-PackDate ([string](D $e 'date'))
    if ([int]$d.DayOfWeek -eq 0 -or [int]$d.DayOfWeek -eq 6) { continue }
    $q = 'is there school on ' + $d.ToString('MMMM d yyyy', [cultureinfo]::GetCultureInfo('en-US'))
    $a = [string](Ask $q).answer
    if (@('closed', 'break', 'no_school_students') -contains [string](D $e 'kind')) {
        Expect ($a.StartsWith('No -')) "'$q' got '$a'"
    } else {
        Expect ($a.StartsWith('No -') -or $a -match 'early dismissal|delayed opening') "'$q' got '$a'"
    }
}
foreach ($id in $ids) {
    if (-not $phoneOf[$id]) { continue }
    Expect (([string](Ask 'phone number' $id).answer).Contains($phoneOf[$id])) "the office number is not in the answer for $id"
}

Write-Host ''
if ($script:bad) { Write-Host ("=== {0} of {1} checks failed: not fit to publish ===" -f $script:bad, $script:checked) -ForegroundColor Red; exit 1 }
Write-Host ("=== the new information passed all {0} checks ===" -f $script:checked) -ForegroundColor Green
exit 0
