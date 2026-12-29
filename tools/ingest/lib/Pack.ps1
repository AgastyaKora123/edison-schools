# Pack.ps1 - knowledge pack assembly helpers: school identity, bell schedules,
#            fact records, and JSON emission.

Set-StrictMode -Version Latest

# ---------------------------------------------------------------- school identity

<#
  Level drives which bell-schedule row a school uses and how we talk about it.
  The district's own School Hours page groups schools as:
    elementary (K-5, incl. the two James Madison schools) | middle | high
  with Edison Success Academy, EELC and FDR Preschool on their own schedules.
#>
$script:SchoolMeta = @{
    'bfes'           = @{ Level = 'elementary'; Short = 'Ben Franklin';   Aliases = @('ben franklin','benjamin franklin','bf','bfes','franklin') }
    'jmes'           = @{ Level = 'elementary'; Short = 'James Monroe';   Aliases = @('james monroe','monroe','jmes','jm') }
    'jomes'          = @{ Level = 'elementary'; Short = 'John Marshall';  Aliases = @('john marshall','marshall','jomes') }
    'les'            = @{ Level = 'elementary'; Short = 'Lincoln';        Aliases = @('lincoln','les') }
    'lind'           = @{ Level = 'elementary'; Short = 'Lindeneau';      Aliases = @('lindeneau','lind') }
    'mlk'            = @{ Level = 'elementary'; Short = 'MLK';            Aliases = @('mlk','martin luther king','king elementary','martin luther king jr') }
    'mpes'           = @{ Level = 'elementary'; Short = 'Menlo Park';     Aliases = @('menlo park','menlo','mpes') }
    'wes'            = @{ Level = 'elementary'; Short = 'Washington';     Aliases = @('washington','wes') }
    'wbk'            = @{ Level = 'elementary'; Short = 'Woodbrook';      Aliases = @('woodbrook','wbk','wbr') }
    'jmis'           = @{ Level = 'elementary'; Short = 'JMI';            Aliases = @('james madison intermediate','jmi','jmis','madison intermediate') }
    'jmps'           = @{ Level = 'elementary'; Short = 'JMP';            Aliases = @('james madison primary','jmp','jmps','madison primary') }
    'hhms'           = @{ Level = 'middle';     Short = 'Herbert Hoover'; Aliases = @('herbert hoover','hoover','hhms') }
    'jams'           = @{ Level = 'middle';     Short = 'John Adams';     Aliases = @('john adams','adams','jams') }
    'tjms'           = @{ Level = 'middle';     Short = 'Thomas Jefferson'; Aliases = @('thomas jefferson','jefferson','tjms','tj') }
    'wwms'           = @{ Level = 'middle';     Short = 'Woodrow Wilson'; Aliases = @('woodrow wilson','wilson','wwms') }
    'ehs'            = @{ Level = 'high';       Short = 'Edison High';    Aliases = @('edison high','ehs','edison high school') }
    'jpshs'          = @{ Level = 'high';       Short = 'J.P. Stevens';   Aliases = @('john p stevens','jp stevens','j p stevens','stevens','jpshs','jps','jp') }
    'successacademy' = @{ Level = 'academy';    Short = 'Edison Success Academy'; Aliases = @('edison success academy','success academy','esa') }
    'eelc'           = @{ Level = 'eelc';       Short = 'EELC';           Aliases = @('edison early learning center','early learning center','eelc') }
    'fdrp'           = @{ Level = 'fdr';        Short = 'FDR Preschool';  Aliases = @('fdr preschool','fdr','roosevelt preschool') }
}

function Get-SchoolMetaFor {
    param([string] $Alias)
    if ($script:SchoolMeta.ContainsKey($Alias)) { return $script:SchoolMeta[$Alias] }
    return @{ Level = 'other'; Short = $Alias; Aliases = @($Alias) }
}

function New-SchoolRecord {
    param(
        [Parameter(Mandatory)] $Org,
        [string] $SectionId = ''
    )
    $alias = [string](Get-Prop $Org 'alias')
    $name  = [string](Get-Prop $Org 'name')
    $url   = [string](Get-Prop $Org 'org_url')
    $meta  = Get-SchoolMetaFor $alias

    # org_url arrives as "host/o/alias" - split into a browsable https URL.
    $host0 = $url
    if ($url -match '^([^/]+)') { $host0 = $Matches[1] }
    $browse = if ($url) { "https://$url" } else { '' }

    return [ordered]@{
        id        = $alias
        name      = $name
        shortName = [string]$meta.Short
        level     = [string]$meta.Level
        aliases   = @($meta.Aliases)
        orgId     = [int](Get-Prop $Org 'id')
        host      = $host0
        url       = $browse
        sectionId = $SectionId
    }
}

# ---------------------------------------------------------------- bell schedules

function Get-TimesFromCell {
    <#
      A School Hours cell holds a start and an end time, e.g. "8:55 AM 3:30 PM".
      Returns @(start, end) as 24h "HH:mm" strings, or $null.
    #>
    param([string] $Cell)
    if (-not $Cell) { return $null }
    $ms = [regex]::Matches($Cell, '(\d{1,2}):(\d{2})\s*([AaPp])\.?[Mm]\.?')
    if ($ms.Count -lt 1) { return $null }
    $times = @()
    foreach ($m in $ms) {
        $h = [int]$m.Groups[1].Value
        $n = [int]$m.Groups[2].Value
        $pm = $m.Groups[3].Value.ToLowerInvariant() -eq 'p'
        if ($pm -and $h -lt 12) { $h += 12 }
        if (-not $pm -and $h -eq 12) { $h = 0 }
        $times += ('{0:00}:{1:00}' -f $h, $n)
    }
    if ($times.Count -eq 1) { return @($times[0], '') }
    return @($times[0], $times[1])
}

function Get-ScheduleRowKind {
    param([string] $Label)
    $l = $Label.ToLowerInvariant()
    if ($l -match 'delayed')                       { return 'delayed' }
    if ($l -match 'single session|early dismissal'){ return 'early' }
    if ($l -match 'regular|full day')              { return 'regular' }
    return ''
}

function Get-BellSchedulesFromTable {
    <#
      Converts one School Hours table into bell records keyed by column.
      Returns @( @{ column = 'ELEMENTARY...'; regular=@{start;end}; delayed=...; early=... } )
    #>
    param([Parameter(Mandatory)] $Rows)

    if (@($Rows).Count -lt 2) { return @() }
    $header = @($Rows)[0]
    # Column 0 is the row label; columns 1..n are audiences.
    $cols = @()
    for ($c = 1; $c -lt @($header).Count; $c++) {
        $cols += [ordered]@{ column = [string]@($header)[$c]; regular = $null; delayed = $null; early = $null }
    }
    if (-not $cols.Count) { return @() }

    foreach ($row in (@($Rows) | Select-Object -Skip 1)) {
        $cells = @($row)
        if ($cells.Count -lt 2) { continue }
        $kind = Get-ScheduleRowKind $cells[0]
        if (-not $kind) { continue }
        for ($c = 1; $c -lt $cells.Count -and ($c - 1) -lt $cols.Count; $c++) {
            $t = Get-TimesFromCell $cells[$c]
            if ($t) { $cols[$c - 1][$kind] = [ordered]@{ start = $t[0]; end = $t[1] } }
        }
    }
    return $cols
}

function Get-LevelsForHoursColumn {
    <#
      Maps a School Hours column header onto the school levels it applies to.

      The COLUMN is checked before the heading, and they are never merged: the
      district's main table sits under the heading "Elementary Schools, Middle
      Schools, Edison High School and John P. Stevens High School", so a
      combined match would label every column 'elementary'. The heading is only
      consulted for the single-column tables (Edison Success Academy, EELC,
      FDR) whose column header is just "FULL DAY".
    #>
    param([string] $Column, [string] $Heading)
    foreach ($src in @([string]$Column, [string]$Heading)) {
        $c = $src.ToLowerInvariant()
        if ($c -match 'success academy')     { return @('academy') }
        if ($c -match 'eelc|early learning') { return @('eelc') }
        if ($c -match '\bfdr\b|preschool')   { return @('fdr') }
        if ($c -match 'elementary')          { return @('elementary') }
        if ($c -match 'middle')              { return @('middle') }
        if ($c -match 'high')                { return @('high') }
    }
    return @()
}

# ---------------------------------------------------------------- printed calendar

$script:DayKinds = @('closed', 'break', 'no_school_students', 'early_dismissal', 'single_session', 'delayed_opening')

function Get-MissingCalendarDays {
    <#
      Days on the district's printed calendar that its feed does not have.

      Edison's feed says nothing about the three make-up days or about most
      elementary schools' conference half days, so the app told parents there
      was school, or a full day, on days its own calendar says otherwise. It
      also drops a day once it has passed, which made "was there school on
      November 5" come back as yes.

      Returns the entries to add. The feed wins on every day it has spoken
      about, and only on those: a feed that has March 22 and nothing more has
      not said that the rest of spring break is off. A day it describes for
      the whole district is left as it says, and so is one it now calls an
      open day - a make-up day that got used.

      A day or two that the feed listed last time and has now dropped, while
      the rest of it came back whole, may have been taken back. The printed
      calendar does not know, so those are "check". So is a day or two off the
      end of a break that the feed still has the most of: that is how a break
      is shortened after a hard winter. When more goes at once, that is a
      calendar half read, and the print stands.
    #>
    param([Parameter(Mandatory)] $Corrections, [object[]] $Calendar, [object[]] $Schools, [datetime] $Today, [object[]] $Was = @())

    $out = New-Object System.Collections.ArrayList
    $from = [string](D $Corrections 'from'); $last = [string](D $Corrections 'until')
    $until = Parse-PackDate $last
    if (-not $until -or $Today.Date -gt $until) { return @() }

    # The last day the feed gives, when it is not the printed one: the snow
    # days have been made up. The half days before it go with it.
    $ends = @(DA $Corrections 'days' | Where-Object { [string](D $_ 'kind') -eq 'last_day' } | ForEach-Object { [string](D $_ 'date') })
    $moved = @($Calendar | Where-Object { Test-YearEdge $_ 'last_day' $from $last } | ForEach-Object { [string](D $_ 'date') } | Sort-Object)
    $moved = if ($ends.Count -and $moved.Count -and $ends -notcontains $moved[-1]) { $moved[-1] } else { '' }

    $covers = { param($e, [string] $day)
        $z = [string](D $e 'endDate'); if (-not $z) { $z = [string](D $e 'date') }
        [string](D $e 'scope') -eq 'district' -and [string]::CompareOrdinal([string](D $e 'date'), $day) -le 0 -and [string]::CompareOrdinal($z, $day) -ge 0 }
    $counts = { param($e) $script:DayKinds -contains [string](D $e 'kind') -or [string](D $e 'title') -match $script:OpenDay }
    $key = $Today.ToString('yyyy-MM-dd')
    $dropped = @($Was | Where-Object { $_ -and -not (D $_ 'printed') -and $script:DayKinds -contains [string](D $_ 'kind') -and [string](D $_ 'scope') -eq 'district' -and
        [string]::CompareOrdinal([string](D $_ 'date'), $key) -gt 0 } | Where-Object {
        $day = [string](D $_ 'date'); -not @($Calendar | Where-Object { (& $counts $_) -and (& $covers $_ $day) }).Count })
    # Said to be dropped before, and still not back.
    $before = @($Was | Where-Object { $_ -and (D $_ 'dropped') })
    if ($dropped.Count -gt 2) { $dropped = @() }

    foreach ($d in (DA $Corrections 'days')) {
        $date = [string](D $d 'date'); $kind = [string](D $d 'kind'); $title = [string](D $d 'title')
        $end = [string](D $d 'endDate'); if (-not $end) { $end = $date }
        $levels = @(DA $d 'levels')

        if ($kind -in @('first_day', 'last_day')) {
            # There is one of each in a year. If the feed has moved it, the
            # printed one is out of date.
            if (@($Calendar | Where-Object { Test-YearEdge $_ $kind $from $last }).Count) { continue }
            [void]$out.Add((New-PrintedDay $Corrections $date $end $title $kind @()))
            continue
        }

        if ($moved -and $kind -in @('early_dismissal', 'single_session') -and $ends -contains $end) {
            # Which of them are half days now is for the district to say.
            if ([string]::CompareOrdinal($moved, $date) -lt 0) { continue }
            $end = $moved; $kind = 'check'; $title = 'Early Dismissal (listed before the last day of school was moved)'
        }

        $here = @($Calendar | Where-Object {
            $s = [string](D $_ 'date'); $e = [string](D $_ 'endDate'); if (-not $e) { $e = $s }
            ($script:DayKinds -contains [string](D $_ 'kind') -or [string](D $_ 'title') -match $script:OpenDay) -and
            [string]::CompareOrdinal($s, $end) -le 0 -and [string]::CompareOrdinal($e, $date) -ge 0 })

        $wasDropped = $false
        if (-not $levels.Count -and -not $here.Count -and ((Parse-PackDate $end) - (Parse-PackDate $date)).TotalDays -lt 2 -and
            @(@($dropped) + @($before) | Where-Object { $_ -and (& $covers $_ $date) }).Count) {
            $wasDropped = $true; $kind = 'check'; $title = "$title (no longer listed in the district's online calendar)"
        }

        # For the district, or for each school the day is for: the days nobody
        # has spoken about. Schools that miss the same days share an entry.
        $whose = if ($levels.Count) { @($Schools | Where-Object { $levels -contains [string](D $_ 'level') } | ForEach-Object { [string](D $_ 'id') }) } else { @('') }
        $groups = [ordered]@{}
        foreach ($id in $whose) {
            $runs = (Get-UnspokenRuns $here $date $end $id) -join ','
            if (-not $runs) { continue }
            if (-not $groups.Contains($runs)) { $groups[$runs] = @() }
            if ($id) { $groups[$runs] = @($groups[$runs]) + $id }
        }
        foreach ($runs in $groups.Keys) {
            foreach ($run in ($runs -split ',')) {
                $a, $b = $run -split '/'
                $gone = $wasDropped; $say = $title; $as = $kind
                $missing = Measure-SchoolDays $a $b
                if (-not $gone -and -not $levels.Count -and $missing -le 2 -and (Measure-SchoolDays $date $end) -gt 2 * $missing -and ($runs -split ',').Count -eq 1 -and
                    @($Was | Where-Object { $_ -and ((D $_ 'dropped') -or -not (D $_ 'printed')) -and $script:DayKinds + 'check' -contains [string](D $_ 'kind') -and (& $covers $_ $a) }).Count) {
                    $gone = $true; $as = 'check'; $say = "$title (no longer listed in the district's online calendar)"
                }
                $entry = New-PrintedDay $Corrections $a $b $say $as @($groups[$runs])
                if ($gone) { $entry['dropped'] = $true }
                [void]$out.Add($entry)
            }
        }
    }
    return $out.ToArray()
}

function Test-YearEdge {
    <# Whether an entry is the district's first or last day, for everybody. #>
    param($Entry, [string] $Kind, [string] $From, [string] $To)
    return [string](D $Entry 'kind') -eq $Kind -and [string](D $Entry 'scope') -eq 'district' -and
        [string](D $Entry 'title') -notmatch '(?i)\b(seniors?|juniors?|freshm[ae]n|grades?|\d+(st|nd|rd|th)|kindergarten\w*|pre-?k\w*|preschool\w*)\b' -and
        [string]::CompareOrdinal([string](D $Entry 'date'), $From) -ge 0 -and
        [string]::CompareOrdinal([string](D $Entry 'date'), $To) -le 0
}

# A district title that says there is school that day, and says it about the
# schools: "Schools Open", "Make-Up Day - School in Session", "Regular School
# Day". Not "Evening Open House", "Board of Education in session 7 PM", "Full Day
# Staff Training" or "Middle School open to visitors", which are about
# something else.
$script:OpenDay = '(?i)^(?!.*\b(no school|closed|not (open|in session)|open(ing)?\s+(house|enrol\w*)|if|unless|may|might|tentative\w*|(middle|high|elementary|primary|intermediate|pre-?\w*|summer|sunday|saturday|night|evening|adult|driving|private|parochial|charter|catholic|nursery)\s+schools?|adult|esl|ged|community|continuing|religious|polling|exams?|tests?|testing|trips?|camps?|programs?|(before|after)[\s-]*(care|school)|day\s*care|clubs?|staff|faculty|teachers?|kindergarten|preschool)\b)' +
    '(?=.*(\b(schools?|classes)\s+((is|are|will\s+be|now|back)\s+)*(open|in\s+session|resumes?|re-?opens?)\b(?=\s*($|[-\u2013\u2014:;,.()!]|for\s+(all\s+)?(students|classes|instruction)\b|as\s+(usual|normal)\b|today\s*($|[-\u2013\u2014:;,.()!])))|' +
    '^([^-\u2013\u2014:(,]*\b(make[\s-]*up|districts?|district[\s-]*wide|schools?|students?|snow)\b[^:(]*[-\u2013\u2014:(,]\s*)?(regular|normal|full)\s+(school\s+)?day(\s+(of\s+(school|instruction)|for\s+(all\s+)?students))?\s*($|[-\u2013\u2014:;,)])))'

function Measure-SchoolDays {
    <# How many weekdays there are from one day to another, both counted. #>
    param([string] $From, [string] $To)
    $n = 0
    for ($d = Parse-PackDate $From; $d -le (Parse-PackDate $To); $d = $d.AddDays(1)) { if ([int]$d.DayOfWeek -notin @(0, 6)) { $n++ } }
    return $n
}

function Get-UnspokenRuns {
    <# "first/last" for each stretch of school days in the range that no entry covers. #>
    param([object[]] $Here, [string] $From, [string] $To, [string] $SchoolId)
    $runs = @(); $start = ''; $stop = ''
    for ($d = Parse-PackDate $From; $d -le (Parse-PackDate $To); $d = $d.AddDays(1)) {
        # A weekend in the middle of a break neither ends it nor starts it.
        if ([int]$d.DayOfWeek -in @(0, 6)) { continue }
        $key = $d.ToString('yyyy-MM-dd')
        $spoken = @($Here | Where-Object {
            $e = [string](D $_ 'endDate'); if (-not $e) { $e = [string](D $_ 'date') }
            ([string](D $_ 'scope') -eq 'district' -or ($SchoolId -and @(DA $_ 'schoolIds') -contains $SchoolId)) -and
            [string]::CompareOrdinal([string](D $_ 'date'), $key) -le 0 -and [string]::CompareOrdinal($e, $key) -ge 0 }).Count
        if ($spoken) {
            if ($start) { $runs += "$start/$stop"; $start = '' }
        } else {
            if (-not $start) { $start = $key }
            $stop = $key
        }
    }
    if ($start) { $runs += "$start/$stop" }
    return $runs
}

function New-PrintedDay {
    param($Corrections, [string] $From, [string] $To, [string] $Title, [string] $Kind, [string[]] $Ids)
    return [ordered]@{
        date      = $From
        endDate   = $To
        title     = $Title
        rawTitle  = $Title
        kind      = $Kind
        scope     = $(if ($Ids.Count) { 'school' } else { 'district' })
        schoolIds = @($Ids)
        allDay    = $true
        startTime = $null
        url       = [string](D $Corrections 'source')
        printed   = $true
    }
}

function Get-CarriedDays {
    <#
      Entries of the file parents have now that a new collection could not
      know about. The feed drops each day once it has passed, and one school's
      calendar may not have answered. Neither is the district taking a day off
      back. Whatever was read this time stands as it was read.

      Days from the printed calendar are not carried: they are worked out
      afresh each time.
    #>
    param([object[]] $Was, [object[]] $Calendar, [string[]] $Unread = @(), [datetime] $Today)
    $key = $Today.ToString('yyyy-MM-dd')
    $from = '{0}-07-01' -f $(if ($Today.Month -ge 7) { $Today.Year } else { $Today.Year - 1 })
    $have = @{}
    foreach ($e in $Calendar) { $have[('{0}|{1}' -f [string](D $e 'date'), [string](D $e 'title')).ToLowerInvariant() + '|' + [string](D $e 'scope') + ((DA $e 'schoolIds') -join ',')] = $true }
    # Whether this feed still lists a day once it is here, or is over. If it
    # does, one that is gone was taken back.
    $listsToday = @($Calendar | Where-Object { [string]::CompareOrdinal([string](D $_ 'date'), $key) -le 0 }).Count -gt 0
    $listsPast = @($Calendar | Where-Object { [string]::CompareOrdinal([string](D $_ 'date'), $key) -lt 0 }).Count -gt 0
    foreach ($e in $Was) {
        if ((D $e 'printed') -or [string]::CompareOrdinal([string](D $e 'date'), $from) -lt 0) { continue }
        if ($have.ContainsKey(('{0}|{1}' -f [string](D $e 'date'), [string](D $e 'title')).ToLowerInvariant() + '|' + [string](D $e 'scope') + ((DA $e 'schoolIds') -join ','))) { continue }
        # Over, or under way: a break that began last week may be gone from a
        # feed that lists what is coming, and is still on.
        $on = [string](D $e 'date'); $end = [string](D $e 'endDate'); if (-not $end) { $end = $on }
        $past = [string]::CompareOrdinal($on, $key) -le 0 -and $script:DayKinds -contains [string](D $e 'kind') -and
                ([string]::CompareOrdinal($end, $key) -lt 0 -or -not $(if ($on -eq $key) { $listsToday } else { $listsPast }))
        if ($past -or @(DA $e 'schoolIds' | Where-Object { $Unread -contains $_ }).Count) { $e }
    }
}

# ---------------------------------------------------------------- facts

function New-FactRecord {
    param(
        [Parameter(Mandatory)][string] $Id,
        [Parameter(Mandatory)][string] $Title,
        [Parameter(Mandatory)][string] $Text,
        [string]   $Url      = '',
        [string]   $SchoolId = '',
        [string[]] $Tags     = @()
    )
    # Collapse the whitespace the CMS leaves behind, and drop rule-off lines
    # ("______") the editors use as separators.
    $t = $Text -replace '_{4,}', ' '
    $t = [regex]::Replace($t, '[ \t]+', ' ')
    $t = [regex]::Replace($t, '(?m)^\s+|\s+$', '')
    $t = [regex]::Replace($t, '(\r?\n){2,}', "`n")
    return [ordered]@{
        id       = $Id
        title    = $Title
        text     = $t.Trim()
        url      = $Url
        schoolId = $SchoolId
        tags     = @($Tags)
    }
}

function Get-FooterContact {
    <#
      Every Apptegy school site renders a "Find Us" footer carrying the
      school's street address plus labelled phone and fax numbers, e.g.

        Lincoln Elementary School 53 Brookville Road Edison , New Jersey 08817
        732.650.5270 (Phone) 732.650.5275 (Fax)

      The footer is markup, not part of page.content, so it is read from the
      rendered homepage text rather than the CMS content tree. Returns
      @{ phone; fax; address } with empty strings for anything absent.
    #>
    param([Parameter(Mandatory)][string] $PageText)

    $res = [ordered]@{ phone = ''; fax = ''; address = '' }

    # Narrow to the footer when we can, so a phone number in page copy does
    # not get mistaken for the main office line.
    $scope = $PageText
    $i = $PageText.IndexOf('Find Us')
    if ($i -ge 0) { $scope = $PageText.Substring($i, [Math]::Min(600, $PageText.Length - $i)) }

    # Match an exact phone shape, not a loose run of digits and separators:
    # the address line ends in a 5-digit zip immediately before the number, and
    # a permissive class swallows "08817 732.650.5300" as one capture.
    $phonePat = '(\(?\d{3}\)?[\s.\-]?\d{3}[\s.\-]?\d{4})'

    $m = [regex]::Match($scope, $phonePat + '\s*\(\s*Phone\s*\)', 'IgnoreCase')
    if ($m.Success) { $res.phone = Format-PhoneDigits $m.Groups[1].Value }

    $m = [regex]::Match($scope, $phonePat + '\s*\(\s*Fax\s*\)', 'IgnoreCase')
    if ($m.Success) { $res.fax = Format-PhoneDigits $m.Groups[1].Value }

    $m = [regex]::Match($scope, '(\d+\s+[A-Za-z0-9 .''\-]{3,45}?)\s*,?\s*(Edison)\s*,?\s*(?:New Jersey|NJ)\s*,?\s*(\d{5})')
    if ($m.Success) {
        $res.address = ('{0}, Edison, NJ {1}' -f ($m.Groups[1].Value -replace '\s+', ' ').Trim(), $m.Groups[3].Value)
    }
    return $res
}

function Format-PhoneDigits {
    param([string] $Raw)
    $d = ($Raw -replace '[^\d]', '')
    if ($d.Length -eq 11 -and $d.StartsWith('1')) { $d = $d.Substring(1) }
    if ($d.Length -ne 10) { return $Raw.Trim() }
    return ('{0}-{1}-{2}' -f $d.Substring(0,3), $d.Substring(3,3), $d.Substring(6,4))
}

function Get-PhonesFromText {
    param([string] $Text)
    $out = @()
    foreach ($m in [regex]::Matches($Text, '(?:\+?1[\s.\-]?)?\(?(\d{3})\)?[\s.\-]?(\d{3})[\s.\-](\d{4})(?:\s*(?:x|ext\.?|extension)\s*(\d{2,6}))?')) {
        $num = '{0}-{1}-{2}' -f $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value
        if ($m.Groups[4].Success) { $num += ' x' + $m.Groups[4].Value }
        if ($out -notcontains $num) { $out += $num }
    }
    return $out
}

function Get-EmailsFromText {
    param([string] $Text)
    $out = @()
    foreach ($m in [regex]::Matches($Text, '[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}')) {
        if ($out -notcontains $m.Value) { $out += $m.Value }
    }
    return $out
}

# ---------------------------------------------------------------- JSON output

function Write-PackJson {
    <#
      Writes UTF-8 (no BOM) JSON. Swift's JSONDecoder is fine with a BOM but
      Set-Content -Encoding utf8 on PS 5.1 adds one, and a BOM breaks naive
      consumers, so we write bytes ourselves.
    #>
    param(
        [Parameter(Mandatory)] $Object,
        [Parameter(Mandatory)][string] $Path,
        [int] $Depth = 12
    )
    $json = $Object | ConvertTo-Json -Depth $Depth
    # PS 5.1 escapes non-ASCII as \uXXXX which is valid JSON - leave it.

    # An empty PowerShell array comes out as null, not [], and that cost us
    # the whole iPhone app: Swift expects a list of tags, found null, and
    # refused to load the information file at all. Every one of its checks
    # failed on the same line. Nothing caught it for months because the
    # PowerShell and browser engines both shrug at a null where a list
    # should be, and because nobody had ever compiled the Swift.
    #
    # Done on the text rather than on the objects, so it cannot be
    # sidestepped by some new field somewhere nobody thought to look.
    $json = [regex]::Replace($json, '("(?:tags|aliases|schoolIds|phones|emails|sectionIds|sectionNames|alerts|screenshots|unread)"\s*:\s*)null', '$1[]')

    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding $false))
    return (Get-Item $Path).Length
}
