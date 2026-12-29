<#
  Answer-Query.ps1 - the Edison Parent answer engine, reference implementation.

  This is the ORACLE. ios/EdisonParent/AnswerEngine.swift is a port of it, and
  tests/questions.jsonl is the contract both must satisfy. If you change
  behaviour here, change it there and rerun tests/Run-Tests.ps1.

  Pipeline:
    normalise -> extract slots (date, school, level, schedule kind)
              -> score intents -> run the winning resolver -> compose answer

  Everything is deterministic and offline: no model call, no network. For the
  question set parents actually ask (is there school, what time, when is the
  break, who do I call) a resolver beats retrieval, because the answer has to
  be a specific date or time, not a paragraph that mentions one.
#>

Set-StrictMode -Version Latest

# ================================================================ loading

function Import-KnowledgePack {
    param([Parameter(Mandatory)][string] $Path)
    $raw = [IO.File]::ReadAllText($Path)
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = [int]::MaxValue
    $ser.RecursionLimit = 2000
    return $ser.DeserializeObject($raw)   # nested Dictionary/Object[]
}

function Import-Rules {
    param([Parameter(Mandatory)][string] $Path)
    return Import-KnowledgePack -Path $Path
}

function D {
    <# Dictionary/array field access that tolerates missing keys. #>
    param($Obj, [string] $Key)
    if ($null -eq $Obj) { return $null }
    # JavaScriptSerializer yields Dictionary<string,object>: its Contains()
    # takes a KeyValuePair, so go through ContainsKey.
    if ($Obj -is [System.Collections.Generic.IDictionary[string, object]]) {
        if ($Obj.ContainsKey($Key)) { return $Obj[$Key] }
        return $null
    }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Key)) { return $Obj[$Key] }
        return $null
    }
    if ($Obj -is [psobject]) {
        $p = $Obj.PSObject.Properties[$Key]
        if ($p) { return $p.Value }
    }
    return $null
}

function DA {
    <# Field access that always yields an array. #>
    param($Obj, [string] $Key)
    $v = D $Obj $Key
    if ($null -eq $v) { return @() }
    return @($v)
}

function Sort-Stable {
    <#
      Sort-Object, keeping equals in the order they came in. The Sort-Object
      in Windows PowerShell 5.1, which the monthly update runs on, does not:
      with two schools' winter breaks starting the same day, which one came
      first was down to the machine. The website and the iPhone keep the order,
      so this does.

      Each key is a script block, a property name, or a table with Expression
      and Descending, as for Sort-Object.
    #>
    param([Parameter(Mandatory, Position = 0)][object[]] $Property, [switch] $Descending, [Parameter(ValueFromPipeline)] $InputObject)
    begin {
        $rows = New-Object System.Collections.ArrayList
        $keys = @(foreach ($k in $Property) {
            $by = $k; $down = [bool]$Descending
            if ($k -is [System.Collections.IDictionary]) { $by = $k['Expression']; if ($k.Contains('Descending')) { $down = [bool]$k['Descending'] } }
            @{ By = $by; Down = $down }
        })
        $order = @(for ($i = 0; $i -lt $keys.Count; $i++) { @{ Expression = [scriptblock]::Create('$_.K' + $i); Descending = $keys[$i].Down } }) +
                 @{ Expression = [scriptblock]::Create('$_.At'); Descending = $false }
    }
    process {
        if ($null -eq $InputObject) { return }
        $row = @{ At = $rows.Count; Of = $InputObject }
        for ($i = 0; $i -lt $keys.Count; $i++) {
            $by = $keys[$i].By
            $row["K$i"] = if ($by -is [scriptblock]) { ForEach-Object -InputObject $InputObject -Process $by } else { $InputObject.$by }
        }
        [void]$rows.Add([pscustomobject]$row)
    }
    end { foreach ($r in ($rows | Sort-Object -Property $order)) { $r.Of } }
}

# ================================================================ text utils

function Normalize-Query {
    param([string] $Q)
    if (-not $Q) { return '' }
    $s = $Q.ToLowerInvariant()
    $s = $s -replace '[\u2018\u2019\u02bc]', "'"
    $s = $s -replace '[\u201c\u201d]', '"'
    $s = $s -replace '&', ' and '
    # keep digits, letters, and the separators dates use
    $s = [regex]::Replace($s, "[^a-z0-9/:'\-\. ]", ' ')
    # "2028-01-04" is one date with its year first. Left as it is, the end of
    # it reads as January 4 of no particular year.
    $s = [regex]::Replace($s, '(^|[^0-9])(20\d{2})([-/.])(\d{1,2})\3(\d{1,2})(?![0-9])', '$1$4/$5/$2')
    # "jan 4 '28", "feb 15 28"
    $s = [regex]::Replace($s, "(\d(?:st|nd|rd|th)?,?\s+)'(\d{2})(?![0-9])", '${1}20$2')
    $s = [regex]::Replace($s, '((?:^|[^a-z])(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s+)(2[7-9]|3\d)(?![0-9a-z:/-]|\s*(?:am|pm|min|hour|day|and|to|or)(?![a-z]))', '${1}20$2')
    # "What are todays hours", "thursdays dismissal time"
    $s = [regex]::Replace($s, '(^|[^a-z])(today|tomorrow|tonight|yesterday)s(?![a-z])', '$1$2''s')
    $s = [regex]::Replace($s, '(^|[^a-z])((?:mon|tues|wednes|thurs|fri)day)s(?= (?:school |early |half |single |delayed |late )*(?:dismissal|schedule|hours|times?|start|opening|session|bells?)(?![a-z]))', '$1$2''s')
    $s = [regex]::Replace($s, '\s+', ' ').Trim()
    # "Closed for MLK" is about the holiday. "Is MLK closed" is about the
    # school.
    return [regex]::Replace($s, '(^|[^a-z])(for|on) (?:mlk|martin luther king)(?: jr)?(?: day)?(?! ?[a-z]*(?: ?(?:school|elementary)))(?![a-z])', '$1$2 mlk day')
}

function Get-NamedYear {
    <#
      The year a question names on its own, or 0: "christmas 2028", "january 4
      next year". Not the two halves of a school year, "2026-27". An answer
      about another year than the one asked for is a wrong answer, however
      right it is about its own.
    #>
    param([string] $Norm, [datetime] $Today)
    $m = [regex]::Match($Norm, '(?<![0-9])(?<!20\d{2}\s*[-/]\s*)(20\d{2})(?!\s*[-/]\s*(?:20)?\d{2}(?![0-9]))(?![0-9])')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    if ($Norm -match '(?<![a-z])next year(?![a-z])') { return $Today.Year + 1 }
    if ($Norm -match '(?<![a-z])last year(?![a-z])') { return $Today.Year - 1 }
    return 0
}

function Get-NamedSchoolYear {
    <#
      The school year a question names, by the year it starts in, or 0:
      "2027-2028", "2027-28", "next school year".
    #>
    param([string] $Norm, [datetime] $Today)
    $m = [regex]::Match($Norm, '(?:^|[^0-9])20(\d{2})\s*[-/]\s*(?:20)?(\d{2})(?![0-9])')
    if ($m.Success -and [int]$m.Groups[2].Value -eq ([int]$m.Groups[1].Value + 1) % 100) { return 2000 + [int]$m.Groups[1].Value }
    $now = if ($Today.Month -ge 7) { $Today.Year } else { $Today.Year - 1 }
    if ($Norm -match '(?<![a-z])next school year(?![a-z])') { return $now + 1 }
    if ($Norm -match '(?<![a-z])last school year(?![a-z])') { return $now - 1 }
    return 0
}

function Get-YearOf {
    <# The year a month falls in, when the question names a year or a school year. #>
    param([int] $Month, [int] $Year, [int] $SchoolYear)
    if ($Year) { return $Year }
    if ($SchoolYear) { if ($Month -ge 7) { return $SchoolYear } else { return $SchoolYear + 1 } }
    return 0
}

function Get-Tokens {
    param([string] $Norm)
    if (-not $Norm) { return @() }
    return @([regex]::Split($Norm, "[^a-z0-9]+") | Where-Object { $_.Length -gt 0 })
}

function Test-ContainsPhrase {
    <# Whole-word phrase containment. #>
    param([string] $Haystack, [string] $Needle)
    if (-not $Needle) { return $false }
    $pat = '(?<![a-z0-9])' + [regex]::Escape($Needle).Replace('\ ', '\s+') + '(?![a-z0-9])'
    return [regex]::IsMatch($Haystack, $pat)
}

function Get-SquashedDoubles {
    <# "dissmisal" and "dismissal" both become "dismisal". #>
    param([string] $Text)
    return [regex]::Replace($Text, '([a-z])\1+', '$1')
}

function Test-ContainsPhrasePlural {
    <#
      Like Test-ContainsPhrase, but lets the last word be plural. "How many
      late starts this year" was finding no schedule kind at all: the word
      list holds "late start" and the whole-word match stopped at the "s".
      Listing every plural by hand is the treadmill; allowing one is not.
    #>
    param([string] $Haystack, [string] $Needle)
    if (-not $Needle) { return $false }
    $pat = '(?<![a-z0-9])' + [regex]::Escape($Needle).Replace('\ ', '\s+') + '(?:es|s)?(?![a-z0-9])'
    return [regex]::IsMatch($Haystack, $pat)
}

# ================================================================ date slots

function New-DateSlot {
    param([datetime] $Start, [datetime] $End, [string] $Kind, [string] $Phrase, [switch] $Holiday)
    return [pscustomobject]@{
        Start  = $Start.Date
        End    = $End.Date
        Kind   = $Kind      # day | range
        Phrase = $Phrase
        Holiday = [bool]$Holiday
    }
}

# ---- days said in relation to another day

$script:CountWords = @{ a = 1; an = 1; one = 1; two = 2; three = 3; four = 4; five = 5; six = 6
                        seven = 7; eight = 8; nine = 9; ten = 10; couple = 2 }
$script:CountPattern = '(?:a (?=couple))?(\d{1,3}|a|an|one|two|three|four|five|six|seven|eight|nine|ten|couple)( of)?'

function Get-CountOf {
    param([string] $Word)
    if ($script:CountWords.ContainsKey($Word)) { return $script:CountWords[$Word] }
    return [int]$Word
}

function Get-Easter {
    <# Easter Sunday, by the anonymous Gregorian method. #>
    param([int] $Y)
    $div = { param($n, $d) [int][math]::Floor($n / $d) }
    $a = $Y % 19; $b = & $div $Y 100; $c = $Y % 100
    $d = & $div $b 4; $e = $b % 4; $f = & $div ($b + 8) 25
    $g = & $div ($b - $f + 1) 3; $h = (19 * $a + $b - $d - $g + 15) % 30
    $i = & $div $c 4; $k = $c % 4; $l = (32 + 2 * $e + 2 * $i - $h - $k) % 7
    $m = & $div ($a + 11 * $h + 22 * $l) 451; $n = $h + $l - 7 * $m + 114
    return [datetime]::new($Y, (& $div $n 31), ($n % 31) + 1)
}

function Get-MovingHoliday {
    <# One year's date for a holiday that moves: see movingHolidays in the rules. #>
    param($Rule, [int] $Y)
    if ([string]$Rule[0] -eq 'easter') { return (Get-Easter $Y).AddDays([int]$Rule[1]) }
    $wd = [int]$Rule[1]; $nth = [int]$Rule[2]
    $first = [datetime]::new($Y, [int]$Rule[0], 1)
    if ($nth -gt 0) {
        $d = $first.AddDays((($wd - [int]$first.DayOfWeek + 7) % 7) + ($nth - 1) * 7)
    } else {
        $last = $first.AddMonths(1).AddDays(-1)
        $d = $last.AddDays(-(([int]$last.DayOfWeek - $wd + 7) % 7))
    }
    return $d.AddDays([int]$Rule[3])
}

function Resolve-HolidaySlot {
    <#
      A holiday whose date changes every year. Some follow a rule ("the third
      Monday in January"). The rest follow another calendar, and are looked
      for on the school's own rather than worked out.
    #>
    param([string] $Norm, [datetime] $Today, $Rules, $Pack, $School)
    $q = $Norm.Replace("'", '')
    $year = Get-NamedYear $Norm $Today
    $sy = if ($year) { 0 } else { Get-NamedSchoolYear $Norm $Today }
    $moving = D $Rules 'movingHolidays'; $listed = D $Rules 'calendarHolidays'
    $names = @()
    if ($moving) { $names += @($moving.Keys) }
    if ($listed) { $names += @($listed.Keys) }
    foreach ($n in ($names | Sort-Object { -$_.Length }, { $_ })) {
        if (-not (Test-ContainsPhrase $q $n)) { continue }
        $dates = @()
        $rule = @(DA $moving $n)
        if ($rule.Count) {
            # Easter and the rest fall in the same half of the year whatever the year.
            if ($sy) { $year = $sy + $(if ((Get-MovingHoliday $rule $Today.Year).Month -ge 7) { 0 } else { 1 }) }
            $years = if ($year) { @($year) } else { @(($Today.Year - 1), ($Today.Year), ($Today.Year + 1)) }
            foreach ($y in $years) { $dates += (Get-MovingHoliday $rule $y) }
        } else {
            $sid = if ($School) { [string](D $School 'id') } else { '' }
            foreach ($e in (DA $Pack 'calendar')) {
                $k = [string](D $e 'kind')
                if ($script:ScheduleKinds -notcontains $k -and $k -ne 'check') { continue }
                if ([string](D $e 'scope') -ne 'district' -and (-not $sid -or @(DA $e 'schoolIds') -notcontains $sid)) { continue }
                $title = ([string](D $e 'title')).ToLowerInvariant()
                if (-not @(DA $listed $n | Where-Object { $title.Contains([string]$_) }).Count) { continue }
                $d = Parse-PackDate ([string](D $e 'date'))
                if ($d -and (-not $year -or $d.Year -eq $year) -and
                    (-not $sy -or ($d -ge [datetime]::new($sy, 7, 1) -and $d -lt [datetime]::new($sy + 1, 7, 1)))) { $dates += $d }
            }
        }
        $best = Get-LikeliestDate $dates $Today
        if (-not $best) { return $null }
        return New-DateSlot $best $best 'day' $n -Holiday
    }
    return $null
}

function Get-LikeliestDate {
    <# The likeliest of them: a past one costs three times as much. #>
    param($Dates, [datetime] $Today)
    $best = $null; $bestScore = [double]::MaxValue
    foreach ($d in @($Dates)) {
        if (-not $d) { continue }
        $delta = ($d - $Today.Date).TotalDays
        $score = if ($delta -ge -3) { [math]::Abs($delta) } else { [math]::Abs($delta) * 3 }
        if ($score -lt $bestScore) { $bestScore = $score; $best = $d }
    }
    return $best
}

function Get-BreakEdge {
    <# The first or the last day of the break a question names, or of Thanksgiving. #>
    param([string] $Rest, [bool] $Before, [datetime] $Today, $Rules, $Pack, $School)
    if ($Rest -match '^(?:the )?thanksgiving(?! (?:break|recess|vacation|holiday))') {
        $t = Resolve-HolidaySlot -Norm 'thanksgiving day' -Today $Today -Rules $Rules -Pack $Pack -School $School
        return $(if ($t) { $t.Start } else { $null })
    }
    # "The break": the next one.
    $next = $Rest -match '^(?:the |our )?(?:break|recess|vacation)(?![a-z])'; $now = $Today.ToString('yyyy-MM-dd')
    $name = if ($next) { '' } else { Resolve-BreakSlot -Norm $Rest -Rules $Rules }
    if (-not $next -and -not $name) { return $null }
    $syn = if ($next) { @('break', 'recess', 'vacation') } else { @(DA (D $Rules 'breaks') $name) }; $sid = if ($School) { [string](D $School 'id') } else { '' }
    $dates = @(foreach ($e in (DA $Pack 'calendar')) {
        if ($script:OffKinds -notcontains [string](D $e 'kind')) { continue }
        if ([string](D $e 'scope') -ne 'district' -and (-not $sid -or @(DA $e 'schoolIds') -notcontains $sid)) { continue }
        $title = ([string](D $e 'title')).ToLowerInvariant()
        if (-not @($syn | Where-Object { $title.Contains([string]$_) }).Count) { continue }
        $end = [string](D $e 'endDate'); if ($Before -or -not $end) { $end = [string](D $e 'date') }
        if ($next -and ([string](D $e 'kind') -ne 'break' -or [string]::CompareOrdinal($end, $now) -lt 0)) { continue }
        Parse-PackDate $end
    })
    if ($next) { return ($dates | Sort-Object | Select-Object -First 1) }
    return Get-LikeliestDate $dates $Today
}

function Resolve-DayWithin {
    <#
      A day named inside a week or a month: "Friday of next week", "next week
      Friday", "Thursday or Friday next week", "the first Friday of March".
      The week was found and the day in it lost, so one day was answered with
      five, or a month. Mirrors dayWithin in web/engine.js.
    #>
    param([string] $Norm, [datetime] $Today, $Rules, $Pack, $School)
    $wd = D $Rules 'weekdays'; $mo = D $Rules 'months'
    if (-not $wd -or -not $mo) { return $null }
    $edge = '(?<![a-z0-9])'
    $names = (@($wd.Keys) | Sort-Object { -$_.Length } | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $months = (@($mo.Keys) | Sort-Object { -$_.Length } | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $at = { param($w) ([int](D $wd $w) + 6) % 7 }            # Monday is 0
    $monday = (Get-WeekStart $Today)
    $week = {
        param($w)
        if ($w -match 'after') { return $monday.AddDays(14) }
        if ($w -match '^(?:last|past)') { return $monday.AddDays(-7) }
        if ($w -match '^this') { return $monday.AddDays($(if ([int]$Today.DayOfWeek -eq 0) { 7 } else { 0 })) }
        return $monday.AddDays(7)
    }
    $notThat = "(?! (?:$names|week|month|year|school|holiday|break|recess|vacation|day)(?![a-z]))"
    $aWeek = "(week after next$notThat|(?:next|this|last|past|coming|following) week)(?:'s)?"
    $join = '\s*(-|to|through|thru|until|till|and|or|/)\s*'
    $days = {
        param($s, $a, $j, $b)
        $x = & $at $a; $y = & $at $b
        if ($x -gt $y -and $j -match '^(?:and|or|/)$') { $x, $y = $y, $x }
        if ($x -ge $y) { return $null }
        $f = $s.AddDays($x); $t = $s.AddDays($y)
        return New-DateSlot $f $t 'range' ('{0} to {1}' -f (Format-DateShort $f), (Format-DateShort $t))
    }

    $m = [regex]::Match($Norm, "$edge($names)$join($names),? (?:(?:of|in|during|on) )?(?:the )?$aWeek(?![a-z])")
    if ($m.Success) { return (& $days (& $week $m.Groups[4].Value) $m.Groups[1].Value $m.Groups[2].Value $m.Groups[3].Value) }
    $m = [regex]::Match($Norm, "$edge(?:the )?$aWeek,? (?:on )?($names)$join($names)(?![a-z])")
    if ($m.Success) { return (& $days (& $week $m.Groups[1].Value) $m.Groups[2].Value $m.Groups[3].Value $m.Groups[4].Value) }
    $m = [regex]::Match($Norm, "$edge($names),? (?:(?:of|in|during|on) )?(?:the )?$aWeek(?![a-z])")
    if ($m.Success) { $d = (& $week $m.Groups[2].Value).AddDays((& $at $m.Groups[1].Value)); return New-DateSlot $d $d 'day' $m.Value }
    $m = [regex]::Match($Norm, "$edge(?:the )?$aWeek,? (?:on )?(?:the )?($names)(?![a-z])")
    if ($m.Success) { $d = (& $week $m.Groups[1].Value).AddDays((& $at $m.Groups[2].Value)); return New-DateSlot $d $d 'day' $m.Value }
    $m = [regex]::Match($Norm, "$edge($names) in $($script:CountPattern) weeks?(?![a-z])")
    if ($m.Success) { $d = $monday.AddDays(7 * (Get-CountOf $m.Groups[2].Value) + (& $at $m.Groups[1].Value)); return New-DateSlot $d $d 'day' $m.Value }

    # "Friday of the first week of March", "the Friday of the week of April 5"
    $m = [regex]::Match($Norm, "$edge($names) (?:of|in|during) (?:the )?((?:(?:first|second|third|last) )?week (?:of|in|before|after) .+)$")
    if ($m.Success) {
        $r = Resolve-DateSlot -Norm $m.Groups[2].Value -Today $Today -Rules $Rules -Pack $Pack -School $School
        if ($r -and $r.Kind -eq 'range' -and [int]($r.End - $r.Start).TotalDays -eq 6) {
            $d = $r.Start.AddDays((& $at $m.Groups[1].Value)); return New-DateSlot $d $d 'day' $m.Value
        }
    }
    $m = [regex]::Match($Norm, "$edge(first|1st|second|2nd|third|3rd|fourth|4th|last) ($names) (?:of|in) (?=(.+)$)(?:next month|this month|last month|$months)(?![a-z])")
    if ($m.Success) {
        $r = Resolve-DateSlot -Norm $m.Groups[3].Value -Today $Today -Rules $Rules -Pack $Pack -School $School
        if ($r -and $r.Kind -eq 'range' -and $r.Start.Day -eq 1 -and ($r.End.Date - $r.Start.Date).TotalDays -ge 27) {
            $w = [int](D $wd $m.Groups[2].Value); $which = $m.Groups[1].Value
            $d = if ($which -eq 'last') { $r.End.Date.AddDays(-(([int]$r.End.DayOfWeek - $w + 7) % 7)) }
                 else {
                     $nth = @{ 'first' = 0; '1st' = 0; 'second' = 1; '2nd' = 1; 'third' = 2; '3rd' = 2; 'fourth' = 3; '4th' = 3 }[$which]
                     $r.Start.Date.AddDays(($w - [int]$r.Start.DayOfWeek + 7) % 7 + 7 * $nth)
                 }
            return New-DateSlot $d $d 'day' $m.Value
        }
    }
    if ([regex]::IsMatch($Norm, "$edge(?:the )?week after next$notThat(?![a-z])")) {
        $s = & $week 'after'
        return New-DateSlot $s $s.AddDays(6) 'range' 'week after next'
    }
    return $null
}

function Get-NoSuchDate {
    <#
      What to say about a date there is no such day as, or '': "February 30",
      "2/30/2027". It was answered with the whole of February, or with today.
    #>
    param([string] $Norm, [datetime] $Today, $Rules)
    $months = D $Rules 'months'
    if (-not $months) { return '' }
    $year = Get-NamedYear $Norm $Today
    $sy = if ($year) { 0 } else { Get-NamedSchoolYear $Norm $Today }
    $alt = (@($months.Keys) | Sort-Object { -$_.Length } | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $not = '(?![0-9/:]|\s*(?:am|pm|a\.m|p\.m|minutes?|mins?|hours?|days?|weeks?|students?|kids?|percent)(?![a-z]))'
    $aYear = '(?:\s*,?\s*(20\d{2})(?!\s*[-/]\s*(?:20)?\d{2}(?![0-9])))?'
    $us = [cultureinfo]::GetCultureInfo('en-US').DateTimeFormat
    $bad = {
        param([int] $Mo, [int] $Day, [int] $Y)
        if (-not $Y) { $Y = Get-YearOf $Mo $year $sy }
        if ($Day -lt 1) { return '' }
        if ($Y) { if ($Day -le [datetime]::DaysInMonth($Y, $Mo)) { return '' } }
        elseif (Resolve-MonthDay -Month $Mo -Day $Day -Year 0 -Today $Today) { return '' }
        $yr = if ($Y) { $Y } else { $Today.Year + $(if ($Mo -lt $Today.Month - 6) { 1 } else { 0 }) }
        $name = $us.GetMonthName($Mo)
        return 'There is no {0} {1}{2}. {0}{3} has {4} days. Which day did you mean?' -f $name, $Day, $(if ($Y) { ", $Y" } else { '' }),
               $(if ($Mo -eq 2) { " $yr" } else { '' }), [datetime]::DaysInMonth($yr, $Mo)
    }
    $n = { param($g) if ($g.Success) { [int]$g.Value } else { 0 } }
    # The end of "February 25 to 30" as well.
    $m = [regex]::Match($Norm, "(?<![a-z])($alt)\.?\s+(\d{1,2})(?:st|nd|rd|th)?\s*(?:-|to|through|thru|until|till|and|or)\s*(?:($alt)\.?\s+)?(\d{1,2})(?:st|nd|rd|th)?$aYear$not")
    if ($m.Success) {
        $m1 = [int](D $months $m.Groups[1].Value)
        $m2 = if ($m.Groups[3].Success) { [int](D $months $m.Groups[3].Value) } else { $m1 }
        $t = & $bad $m1 ([int]$m.Groups[2].Value) (& $n $m.Groups[5])
        if (-not $t -and [int]$m.Groups[4].Value -le 31) { $t = & $bad $m2 ([int]$m.Groups[4].Value) (& $n $m.Groups[5]) }
        if ($t) { return $t }
    }
    $m = [regex]::Match($Norm, "(?<![a-z])($alt)\.?\s+(\d{1,2})(?:st|nd|rd|th)?$aYear$not")
    if ($m.Success) {
        # "March 45" is a slip. "The May 90 day review" is not a date.
        if ([int]$m.Groups[2].Value -le 31 -or $m.Groups[3].Success -or $Norm -match '[0-9]$') {
            return (& $bad ([int](D $months $m.Groups[1].Value)) ([int]$m.Groups[2].Value) (& $n $m.Groups[3]))
        }
        return ''
    }
    $m = [regex]::Match($Norm, "(?<![0-9:./-])(\d{1,2})(?:st|nd|rd|th)?\s+(?:day\s+)?(?:of\s+)?($alt)\.?$aYear(?![0-9a-z])")
    if ($m.Success) {
        if ([int]$m.Groups[1].Value -gt 31) { return '' }
        return (& $bad ([int](D $months $m.Groups[2].Value)) ([int]$m.Groups[1].Value) (& $n $m.Groups[3]))
    }

    $m = [regex]::Match($Norm, '(?<![0-9/.:-])(\d{1,2})([/-])(\d{1,2})(?:\2(\d{4}|\d{2}))?(?![0-9/-])')
    if (-not $m.Success) { return '' }
    $mo = [int]$m.Groups[1].Value; $d = [int]$m.Groups[3].Value; $said = $m.Groups[4].Value
    $y = if ($said) { [int]$said + $(if ([int]$said -lt 100) { 2000 } else { 0 }) } else { 0 }
    if ($mo -ge 1 -and $mo -le 12 -and $d -ge 1 -and $d -le 31) {
        if ($said -or $m.Groups[2].Value -eq '/') { return (& $bad $mo $d $y) }
        return ''
    }
    if (-not $said) { return '' }                            # "24/7", "50/50"
    $turned = if ($d -ge 1 -and $d -le 12 -and $mo -ge 1) { Resolve-MonthDay -Month $d -Day $mo -Year $y -Today $Today } else { $null }
    if ($turned) { return "I can't read $mo/$d/$said as a date. If you mean $(Format-DateLong $turned), ask with the month first: $d/$mo/$said." }
    return "I can't read $mo/$d/$said as a date. Put the month first, like 1/15/$said."
}

function Resolve-RelativeSlot {
    <#
      "in 3 days", "a week from Monday", "two weeks ago", "the day after
      Christmas", "the Friday after Thanksgiving", "the week of April 5".
      These used to be read as today, because the words around the day were
      not understood and the day itself was never found.
    #>
    param([string] $Norm, [datetime] $Today, $Rules, $Pack, $School)
    $num = $script:CountPattern
    $edge = '(?<![a-z0-9])'
    $m = [regex]::Match($Norm, $edge + 'in ' + $num + ' (day|week)s?(?![a-z0-9])')
    if ($m.Success) {
        # "Friday in two weeks" is a Friday.
        if ($m.Groups[3].Value -eq 'week') {
            $r = Resolve-DayWithin -Norm $Norm -Today $Today -Rules $Rules -Pack $Pack -School $School
            if ($r) { return $r }
        }
        $d = $Today.AddDays((Get-CountOf $m.Groups[1].Value) * $(if ($m.Groups[3].Value -eq 'week') { 7 } else { 1 }))
        return New-DateSlot $d $d 'day' $m.Value
    }
    $m = [regex]::Match($Norm, $edge + $num + ' (day|week)s? ago(?![a-z0-9])')
    if ($m.Success) {
        $d = $Today.AddDays(-(Get-CountOf $m.Groups[1].Value) * $(if ($m.Groups[3].Value -eq 'week') { 7 } else { 1 }))
        return New-DateSlot $d $d 'day' $m.Value
    }

    # Something counted from another day, which is worked out on its own.
    $from = {
        param([string] $Rest)
        if ($Rest -match '^now(?![a-z0-9])') { return New-DateSlot $Today $Today 'day' 'now' }
        $r = Resolve-DateSlot -Norm $Rest -Today $Today -Rules $Rules -Pack $Pack -School $School
        if ($r -and $r.Kind -eq 'day') { return $r }
        return $null
    }
    $m = [regex]::Match($Norm, $edge + $num + ' (day|week)s? (before|after|from) (.+)$')
    if ($m.Success) {
        $r = & $from $m.Groups[5].Value
        if ($r) {
            $n = (Get-CountOf $m.Groups[1].Value) * $(if ($m.Groups[3].Value -eq 'week') { 7 } else { 1 })
            $d = $r.Start.AddDays($(if ($m.Groups[4].Value -eq 'before') { -$n } else { $n }))
            return New-DateSlot $d $d 'day' $m.Value -Holiday:$r.Holiday
        }
    }
    $m = [regex]::Match($Norm, $edge + 'day (before|after) (.+)$')
    if ($m.Success -and $Norm -notmatch '(?:^|[^a-z])last (?:\w+ )?day before(?![a-z])') {
        $step = if ($m.Groups[1].Value -eq 'before') { -1 } else { 1 }
        # "Christmas break" is not Christmas.
        $r = if ($m.Groups[2].Value -match '(?:^|[^a-z])(?:break|recess|vacation)(?![a-z])') { $null } else { & $from $m.Groups[2].Value }
        if (-not $r) {
            $edgeDay = Get-BreakEdge -Rest $m.Groups[2].Value -Before ($step -lt 0) -Today $Today -Rules $Rules -Pack $Pack -School $School
            if ($edgeDay) {
                # The day before spring break is the Friday, though it starts on
                # Monday.
                $d = $edgeDay.AddDays($step)
                while ([int]$d.DayOfWeek % 6 -eq 0) { $d = $d.AddDays($step) }
                return New-DateSlot $d $d 'day' $m.Value -Holiday
            }
            $r = & $from $m.Groups[2].Value
        }
        if ($r) {
            $d = $r.Start.AddDays($step)
            return New-DateSlot $d $d 'day' $m.Value -Holiday:$r.Holiday
        }
    }
    $r = Resolve-DayWithin -Norm $Norm -Today $Today -Rules $Rules -Pack $Pack -School $School
    if ($r) { return $r }
    $m = [regex]::Match($Norm, $edge + 'week (of|before|after) (.+)$')
    if ($m.Success) {
        $r = & $from $m.Groups[2].Value
        if ($r) {
            $s = (Get-WeekStart $r.Start).AddDays($(switch ($m.Groups[1].Value) { 'of' { 0 } 'before' { -7 } default { 7 } }))
            return New-DateSlot $s $s.AddDays(6) 'range' ('the week of ' + (Format-DateShort $s))
        }
    }
    $wd = D $Rules 'weekdays'
    if ($wd) {
        $alt = (@($wd.Keys) | Sort-Object { -$_.Length } | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $m = [regex]::Match($Norm, $edge + '(' + $alt + ') (before|after) (.+)$')
        if ($m.Success) {
            $r = & $from $m.Groups[3].Value
            if ($r) {
                $back = ([int]$r.Start.DayOfWeek - [int](D $wd $m.Groups[1].Value) + 7) % 7
                if (-not $back) { $back = 7 }
                $d = $r.Start.AddDays($(if ($m.Groups[2].Value -eq 'before') { -$back } else { 7 - $back % 7 }))
                return New-DateSlot $d $d 'day' $m.Value -Holiday:$r.Holiday
            }
        }
    }
    return $null
}

function Resolve-DateSlot {
    <#
      Finds a date reference in the query. Returns a date slot or $null.
      $Today is injected so tests are stable.
    #>
    param(
        [Parameter(Mandatory)][string] $Norm,
        [Parameter(Mandatory)][datetime] $Today,
        [Parameter(Mandatory)] $Rules,
        $Pack,
        $School
    )

    $year = Get-NamedYear $Norm $Today
    $sy = if ($year) { 0 } else { Get-NamedSchoolYear $Norm $Today }

    # "How many days off in three weeks" counts; it does not name a day.
    if (-not (Test-AsksForCount -Norm $Norm)) {
        $rel = Resolve-RelativeSlot -Norm $Norm -Today $Today -Rules $Rules -Pack $Pack -School $School
        if ($rel) { return $rel }
    }

    # 1. "this week" / "next week" / "this month"
    # "The last week of March" is not last week.
    $mn = (@((D $Rules 'months').Keys) | Sort-Object { -$_.Length } | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $wk = [regex]::Match($Norm, "(?:^|[^a-z])(first|second|third|last) week (?:of|in) ($mn)(?![a-z])")
    if ($wk.Success) {
        $mo = [int](D (D $Rules 'months') $wk.Groups[2].Value)
        $y = Get-YearOf $mo $year $sy
        if (-not $y) { $y = $Today.Year; if ($mo -lt $Today.Month - 6) { $y++ } }
        $s = [datetime]::new($y, $mo, 1); $wd = [int]$s.DayOfWeek
        $from = if ($wk.Groups[1].Value -eq 'last') { Get-WeekStart $s.AddMonths(1).AddDays(-1) }
                else { (Get-WeekStart $s.AddDays($(if ($wd -eq 6) { 2 } elseif ($wd -eq 0) { 1 } else { 0 }))).AddDays(@{ first = 0; second = 7; third = 14 }[$wk.Groups[1].Value]) }
        return New-DateSlot $from $from.AddDays(6) 'range' "the $($wk.Groups[1].Value) week of $($wk.Groups[2].Value)"
    }

    if (Test-ContainsPhrase $Norm 'last week') {
        $s = (Get-WeekStart $Today).AddDays(-7)
        return New-DateSlot $s $s.AddDays(6) 'range' 'last week'
    }
    if (Test-ContainsPhrase $Norm 'last month') {
        $s = [datetime]::new($Today.Year, $Today.Month, 1).AddMonths(-1)
        return New-DateSlot $s $s.AddMonths(1).AddDays(-1) 'range' 'last month'
    }
    if (Test-ContainsPhrase $Norm 'next week') {
        $mon = Get-WeekStart $Today
        $s = $mon.AddDays(7)
        return New-DateSlot $s $s.AddDays(6) 'range' 'next week'
    }
    if (Test-ContainsPhrase $Norm 'this week') {
        # Asked on a Sunday, it is the week that starts tomorrow.
        $s = (Get-WeekStart $Today).AddDays($(if ([int]$Today.DayOfWeek -eq 0) { 7 } else { 0 }))
        return New-DateSlot $s $s.AddDays(6) 'range' 'this week'
    }
    if (Test-ContainsPhrase $Norm 'next month') {
        $s = (Get-Date -Year $Today.Year -Month $Today.Month -Day 1).AddMonths(1)
        return New-DateSlot $s $s.AddMonths(1).AddDays(-1) 'range' 'next month'
    }
    if (Test-ContainsPhrase $Norm 'this month') {
        $s = Get-Date -Year $Today.Year -Month $Today.Month -Day 1
        return New-DateSlot $s.Date $s.AddMonths(1).AddDays(-1).Date 'range' 'this month'
    }

    # "Tomorrow and Friday": all of it. A time of day is asked of one day.
    $wdw = D $Rules 'weekdays'
    if ($wdw -and $Norm -notmatch '\btime\b|^when\b') {
        $any = (@($wdw.Keys) | Sort-Object { -$_.Length } | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $m = [regex]::Match($Norm, "(?:^|[^a-z])(today|tomorrow)\s*(?:and|or|through|thru|to|until)\s*(tomorrow|$any)(?![a-z])")
        if ($m.Success -and $m.Groups[1].Value -ne $m.Groups[2].Value) {
            $a = $Today.Date.AddDays($(if ($m.Groups[1].Value -eq 'tomorrow') { 1 } else { 0 }))
            $z = if ($m.Groups[2].Value -eq 'tomorrow') { $Today.Date.AddDays(1) } else { Get-NextWeekday -From $a -Weekday ([int](D $wdw $m.Groups[2].Value)) -StrictlyAfter }
            return New-DateSlot $a $z 'range' ('{0} to {1}' -f (Format-DateShort $a), (Format-DateShort $z))
        }
    }

    # 2. relative day words - longest phrase first so "day after tomorrow"
    #    is not eaten by "tomorrow".
    $dw = D $Rules 'dateWords'
    if ($dw) {
        $words = @($dw.Keys) | Sort-Object { -$_.Length }
        foreach ($w in $words) {
            if (Test-ContainsPhrase $Norm $w) {
                $off = [int](D (D $dw $w) 'offsetDays')
                $d = $Today.AddDays($off)
                return New-DateSlot $d $d 'day' $w
            }
        }
    }

    # 3. explicit month + day  ("november 25", "25 november", "nov 25th")
    $months = D $Rules 'months'
    if ($months) {
        $names = @($months.Keys) | Sort-Object { -$_.Length }
        $alt = ($names | ForEach-Object { [regex]::Escape($_) }) -join '|'

        # "Jan 15-18", "January 15 to January 19", "march 22 and 26": all of it.
        $m = [regex]::Match($Norm, "(?:^|[^a-z])($alt)\.?\s+(\d{1,2})(?:st|nd|rd|th)?\s*(?:-|to|through|thru|until|till|and|or)\s*(?:($alt)\.?\s+)?(\d{1,2})(?:st|nd|rd|th)?(?:\s*,?\s*(\d{4}))?(?![0-9/:]|\s*(?:am|pm|hours?|minutes?|days?|weeks?)(?![a-z]))")
        if ($m.Success) {
            $m1 = [int](D $months $m.Groups[1].Value)
            $m2 = if ($m.Groups[3].Success) { [int](D $months $m.Groups[3].Value) } else { $m1 }
            $over = if ($m2 -lt $m1) { 1 } else { 0 }
            $y1 = if ($m.Groups[5].Success) { [int]$m.Groups[5].Value - $over } else { Get-YearOf $m1 $year $sy }
            $a = Resolve-MonthDay -Month $m1 -Day ([int]$m.Groups[2].Value) -Year $y1 -Today $Today
            $z = if ($a) { Resolve-MonthDay -Month $m2 -Day ([int]$m.Groups[4].Value) -Year ($a.Year + $over) -Today $Today } else { $null }
            if ($z -and $z -gt $a -and ($z - $a).TotalDays -le 45) {
                return New-DateSlot $a $z 'range' ('{0} to {1}' -f (Format-DateShort $a), (Format-DateShort $z))
            }
        }

        $m = [regex]::Match($Norm, "(?<![a-z])($alt)\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:\s*,?\s*(\d{4})(?!\s*[-/]\s*(?:20)?\d{2}(?![0-9])))?(?![0-9])")
        if (-not $m.Success) {
            $m = [regex]::Match($Norm, "(?<![0-9])(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?($alt)\.?(?:\s*,?\s*(\d{4})(?!\s*[-/]\s*(?:20)?\d{2}(?![0-9])))?(?![0-9])")
            if ($m.Success) {
                $d = Resolve-MonthDay -Month ([int](D $months $m.Groups[2].Value)) `
                                      -Day ([int]$m.Groups[1].Value) `
                                      -Year $(if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { Get-YearOf ([int](D $months $m.Groups[2].Value)) $year $sy }) `
                                      -Today $Today
                if ($d) { return New-DateSlot $d $d 'day' $m.Value.Trim() }
            }
        } else {
            $d = Resolve-MonthDay -Month ([int](D $months $m.Groups[1].Value)) `
                                  -Day ([int]$m.Groups[2].Value) `
                                  -Year $(if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { Get-YearOf ([int](D $months $m.Groups[1].Value)) $year $sy }) `
                                  -Today $Today
            if ($d) { return New-DateSlot $d $d 'day' $m.Value.Trim() }
        }

        # bare month name = that whole month
        foreach ($n in $names) {
            if (Test-ContainsPhrase $Norm $n) {
                $mo = [int](D $months $n)
                $yr = $Today.Year
                $named = Get-YearOf $mo $year $sy
                if ($named) { $yr = $named }
                elseif ($mo -lt $Today.Month - 6) { $yr++ }
                $s = Get-Date -Year $yr -Month $mo -Day 1
                return New-DateSlot $s.Date $s.AddMonths(1).AddDays(-1).Date 'range' $(if ($named) { "$n $yr" } else { $n })
            }
        }
    }

    # 4. numeric  M/D, M/D/YY, M-D
    $m = [regex]::Match($Norm, '(?<![0-9])(\d{1,2})[/\-](\d{1,2})(?:[/\-](\d{2,4}))?(?![0-9])')
    if ($m.Success) {
        $yr = Get-YearOf ([int]$m.Groups[1].Value) $year $sy
        if ($m.Groups[3].Success) {
            $yr = [int]$m.Groups[3].Value
            if ($yr -lt 100) { $yr += 2000 }
        }
        $d = Resolve-MonthDay -Month ([int]$m.Groups[1].Value) -Day ([int]$m.Groups[2].Value) -Year $yr -Today $Today
        if ($d) { return New-DateSlot $d $d 'day' $m.Value }
    }

    # 4b. named holidays. The calendar wins where it names the day itself, so
    #     "thanksgiving" lands on Thanksgiving Recess rather than a bare date.
    $hol = D $Rules 'holidays'
    if ($hol) {
        $names = @($hol.Keys) | Sort-Object { -$_.Length }
        foreach ($n in $names) {
            if (-not (Test-ContainsPhrase $Norm $n)) { continue }
            $md = @(DA $hol $n)
            if ($md.Count -lt 2) { continue }
            $d = Resolve-MonthDay -Month ([int]$md[0]) -Day ([int]$md[1]) -Year (Get-YearOf ([int]$md[0]) $year $sy) -Today $Today
            if ($d) { return New-DateSlot $d $d 'day' $n -Holiday }
        }
    }
    $moved = Resolve-HolidaySlot -Norm $Norm -Today $Today -Rules $Rules -Pack $Pack -School $School
    if ($moved) { return $moved }

    # 5. weekday names.  "next friday" = first Friday strictly after today;
    #    bare / "this" friday = first Friday from today onward.
    $wd = D $Rules 'weekdays'
    if ($wd) {
        $names = @($wd.Keys) | Sort-Object { -$_.Length }, { [int](D $wd $_) }
        $any = ($names | ForEach-Object { [regex]::Escape($_) }) -join '|'
        # "Monday the 18th" is the 18th. The Monday that is nearest may not be.
        $m = [regex]::Match($Norm, "(?:^|[^a-z])($any)\s*,?\s+(?:the\s+)?(\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])")
        if ($m.Success) {
            $d = Get-NextDayOfMonth ([int]$m.Groups[2].Value) $Today ([int](D $wd $m.Groups[1].Value))
            if ($d) { return New-DateSlot $d $d 'day' ('{0} the {1}' -f $m.Groups[1].Value, $m.Groups[2].Value) }
        }
        # "Friday and Monday", "Monday through Thursday": all of it.
        $m = [regex]::Match($Norm, "(?:^|[^a-z])(?:(next|last|past)\s+)?($any)\s*(?:-|to|through|thru|until|till|and|or|/)\s*($any)(?![a-z])")
        if ($m.Success -and $m.Groups[1].Value -notin @('last', 'past') -and (D $wd $m.Groups[2].Value) -ne (D $wd $m.Groups[3].Value)) {
            $a = Get-NextWeekday -From $Today -Weekday ([int](D $wd $m.Groups[2].Value)) -StrictlyAfter:($m.Groups[1].Value -eq 'next')
            $z = Get-NextWeekday -From $a -Weekday ([int](D $wd $m.Groups[3].Value)) -StrictlyAfter
            return New-DateSlot $a $z 'range' ('{0} to {1}' -f (Format-DateShort $a), (Format-DateShort $z))
        }
        foreach ($n in $names) {
            if (-not (Test-ContainsPhrase $Norm $n)) { continue }
            $target = [int](D $wd $n)
            $isNext = [regex]::IsMatch($Norm, '(?<![a-z])(?:next|coming)\s+' + [regex]::Escape($n))
            if ([regex]::IsMatch($Norm, '(?<![a-z])(last|past)\s+' + [regex]::Escape($n))) {
                $back = ([int]$Today.DayOfWeek - $target + 7) % 7
                if (-not $back) { $back = 7 }
                $d = $Today.AddDays(-$back)
                return New-DateSlot $d $d 'day' "last $n"
            }
            # "Was school closed on Monday" is about the one that has been.
            if (-not $isNext -and $Norm -match "^(?:(?:so|and|but|why|how come)\s+)*(?:was|were|did|had)(?:n't)?\b") {
                $d = $Today.Date.AddDays(-(([int]$Today.DayOfWeek - $target + 7) % 7))
                return New-DateSlot $d $d 'day' $n
            }
            $d = Get-NextWeekday -From $Today -Weekday $target -StrictlyAfter:$isNext
            return New-DateSlot $d $d 'day' $(if ($isNext) { "next $n" } else { $n })
        }
    }

    # 6. the weekend: this one, unless they said next
    if (Test-ContainsPhrase $Norm 'weekend') {
        $next = Test-ContainsPhrase $Norm 'next weekend'
        $s = if ([int]$Today.DayOfWeek -eq 0 -and -not $next) { $Today.Date }
             else { (Get-NextWeekday -From $Today -Weekday 6).AddDays($(if ($next) { 7 } else { 0 })) }
        $e = if ([int]$s.DayOfWeek -eq 0) { $s } else { $s.AddDays(1) }
        return New-DateSlot $s $e 'range' $(if ($next) { 'next weekend' } else { 'this weekend' })
    }

    return $null
}

function Resolve-MonthDay {
    param([int] $Month, [int] $Day, [int] $Year, [datetime] $Today)
    if ($Month -lt 1 -or $Month -gt 12 -or $Day -lt 1 -or $Day -gt 31) { return $null }
    if ($Year -gt 0) {
        if ($Day -gt [datetime]::DaysInMonth($Year, $Month)) { return $null }      # February 30
        try { return (Get-Date -Year $Year -Month $Month -Day $Day).Date } catch { return $null }
    }
    # No year given: pick the reading nearest to today, preferring the future.
    # "when is march 10" asked in November means next March, not last March.
    $best = $null; $bestScore = [double]::MaxValue
    # Each element is parenthesised on purpose: in @($a.Year - 1, $a.Year, ...)
    # PowerShell binds the comma list as the right operand of the subtraction
    # and fails with "Object[] does not contain op_Subtraction".
    foreach ($y in @(($Today.Year - 1), ($Today.Year), ($Today.Year + 1))) {
        if ($Day -gt [datetime]::DaysInMonth($y, $Month)) { continue }
        try { $cand = (Get-Date -Year $y -Month $Month -Day $Day).Date } catch { continue }
        $delta = ($cand - $Today.Date).TotalDays
        # future dates are cheap, past dates cost 3x
        $score = if ($delta -ge -3) { [math]::Abs($delta) } else { [math]::Abs($delta) * 3 }
        if ($score -lt $bestScore) { $bestScore = $score; $best = $cand }
    }
    return $best
}

function Get-NextDayOfMonth {
    <# "The 18th": the next one, or the next that is the weekday they said. #>
    param([int] $Day, [datetime] $Today, $Weekday = $null)
    $first = $null
    if ($Day -lt 1) { return $null }
    for ($i = 0; $i -lt 4; $i++) {
        $s = [datetime]::new($Today.Year, $Today.Month, 1).AddMonths($i)
        $d = $s.AddDays($Day - 1)
        if ($d.Month -ne $s.Month -or $d -lt $Today.Date) { continue }
        if ($null -eq $Weekday -or [int]$d.DayOfWeek -eq [int]$Weekday) { return $d }
        if (-not $first) { $first = $d }
    }
    return $first
}

function Get-WeekStart {
    # Monday-based week start.
    param([datetime] $D)
    $dow = [int]$D.DayOfWeek          # Sunday = 0
    $back = if ($dow -eq 0) { 6 } else { $dow - 1 }
    return $D.Date.AddDays(-$back)
}

function Get-NextWeekday {
    param([datetime] $From, [int] $Weekday, [switch] $StrictlyAfter)
    $start = if ($StrictlyAfter) { $From.Date.AddDays(1) } else { $From.Date }
    for ($i = 0; $i -lt 8; $i++) {
        $d = $start.AddDays($i)
        if ([int]$d.DayOfWeek -eq $Weekday) { return $d }
    }
    return $From.Date
}

# ================================================================ other slots

function Resolve-SchoolSlot {
    <# Longest alias wins, so "james madison primary" beats "madison". #>
    param([string] $Norm, [Parameter(Mandatory)] $Pack)
    $Norm = [regex]::Replace($Norm, '(^|[^a-z])(for|on) mlk day(?![a-z])', '$1$2 the holiday')
    $best = $null; $bestLen = 0
    foreach ($s in (DA $Pack 'schools')) {
        $cands = @([string](D $s 'name'), [string](D $s 'shortName')) + @(DA $s 'aliases')
        foreach ($c in $cands) {
            $c = ([string]$c).ToLowerInvariant().Trim()
            if ($c.Length -lt 2) { continue }
            if ((Test-ContainsPhrase $Norm $c) -and $c.Length -gt $bestLen) {
                $best = $s; $bestLen = $c.Length
            }
        }
    }
    return $best
}

function Test-FitsLevel {
    <# Whether a saved school is one the question can be about. #>
    param($School, [string] $Level)
    if ($null -eq $School) { return $false }
    $own = [string](D $School 'level')
    return (-not $Level -or -not $own -or $own -eq $Level)
}

function Resolve-LevelSlot {
    param([string] $Norm, [Parameter(Mandatory)] $Rules)
    $lw = D $Rules 'levelWords'
    if (-not $lw) { return $null }
    $hits = @()
    foreach ($lvl in @($lw.Keys)) {
        foreach ($w in (DA $lw $lvl)) {
            if (Test-ContainsPhrasePlural $Norm ([string]$w)) { $hits += [pscustomobject]@{ Level = $lvl; Len = ([string]$w).Length } }
        }
    }
    if (-not $hits.Count) { return $null }
    return ($hits | Sort-Stable Len -Descending | Select-Object -First 1).Level
}

function Resolve-ScheduleKindSlot {
    param([string] $Norm, [Parameter(Mandatory)] $Rules)
    $sw = D $Rules 'scheduleWords'
    if (-not $sw) { return $null }
    $best = $null; $bestLen = 0
    foreach ($k in @($sw.Keys)) {
        foreach ($w in (DA $sw $k)) {
            $w = [string]$w
            if ((Test-ContainsPhrasePlural $Norm $w) -and $w.Length -gt $bestLen) { $best = $k; $bestLen = $w.Length }
        }
    }
    if ($best) { return $best }

    # Last resort: squash repeated letters, so "dissmisal" and "dismissal"
    # both become "dismisal". Doubled or dropped double letters are far and
    # away the commonest typo in these particular words. Only on words of six
    # letters or more, because on short words it destroys meaning: "off"
    # would squash to "of", and a day off is not a day of.
    $squashed = Get-SquashedDoubles $Norm
    foreach ($k in @($sw.Keys)) {
        foreach ($w in (DA $sw $k)) {
            $w = [string]$w
            if (($w -replace '[^a-z]', '').Length -lt 6) { continue }
            if ((Test-ContainsPhrasePlural $squashed (Get-SquashedDoubles $w)) -and $w.Length -gt $bestLen) {
                $best = $k; $bestLen = $w.Length
            }
        }
    }
    return $best
}

function Resolve-BreakSlot {
    param([string] $Norm, [Parameter(Mandatory)] $Rules)
    $br = D $Rules 'breaks'
    if (-not $br) { return $null }
    $best = $null; $bestLen = 0
    foreach ($k in @($br.Keys)) {
        foreach ($w in (DA $br $k)) {
            $w = [string]$w
            if ((Test-ContainsPhrase $Norm $w) -and $w.Length -gt $bestLen) { $best = $k; $bestLen = $w.Length }
        }
    }
    return $best
}

# ================================================================ intent scoring

function Test-NamesOwnTopic {
    <#
      Does this question name a topic of its own?

      "What about Tuesday?" does not - it is pure reference, and means
      whatever the last question meant. "What about transportation?" does, and
      must not be answered as if it were still about closing times.

      Anything left after removing filler, dates and school names counts.
    #>
    param(
        [Parameter(Mandatory)][string] $Norm,
        [Parameter(Mandatory)] $Pack,
        [Parameter(Mandatory)] $Rules
    )

    $stop = @('what','when','where','who','how','why','is','are','do','does','did','the','a','an',
              'my','our','i','we','you','to','for','of','in','on','at','it','its','be','can','could',
              'should','would','will','there','their','and','or','if','about','from','me','kid','kids',
              'child','children','son','daughter','school','schools','district','please','tell',
              'but','ok','okay','so','then','also','what if') + (Get-DistrictInfo $Pack).NameWords

    $dateish = @{}
    foreach ($k in @((D $Rules 'dateWords').Keys)) { $dateish[$k] = $true }
    foreach ($k in @((D $Rules 'weekdays').Keys))  { $dateish[$k] = $true }
    foreach ($k in @((D $Rules 'months').Keys))    { $dateish[$k] = $true }
    foreach ($k in @('week','weekend','month','day','today','tomorrow','next','this','last')) { $dateish[$k] = $true }

    $schoolWords = @{}
    foreach ($s in (DA $Pack 'schools')) {
        $terms = @([string](D $s 'name'), [string](D $s 'shortName')) + @(DA $s 'aliases')
        foreach ($t in $terms) {
            foreach ($w in (Get-Tokens ([string]$t).ToLowerInvariant())) { $schoolWords[$w] = $true }
        }
    }

    foreach ($w in (Get-Tokens $Norm)) {
        if ($stop -contains $w) { continue }
        if ($dateish.ContainsKey($w)) { continue }
        if ($schoolWords.ContainsKey($w)) { continue }
        if ($w -match '^\d+(st|nd|rd|th)?$') { continue }
        return $true
    }
    return $false
}

function Test-FollowUp {
    <#
      Is this question leaning on the one before it?

      Either it opens like a follow-up ("what about Tuesday", "and Friday?"),
      or it is too short to stand alone ("what time?", "Lincoln?").
    #>
    param([Parameter(Mandatory)][string] $Norm)

    if ($Norm -match '^(what|how) about\b')        { return $true }
    if ($Norm -match '^(and|but|ok|okay|so)\b')    { return $true }
    if ($Norm -match '^what if\b')                 { return $true }
    if ($Norm -match '^(then|also)\b')             { return $true }

    # Three words or fewer with no verb of its own: "what time?", "next week?"
    $words = @(Get-Tokens $Norm)
    if ($words.Count -le 3 -and $Norm -notmatch '\b(is|are|do|does|can|when|where|who|how)\b.*\b(school|open|closed)\b') {
        return $true
    }
    return $false
}

function Get-IntentScores {
    param([string] $Norm, [Parameter(Mandatory)] $Rules)
    $tokens = Get-Tokens $Norm
    $tokSet = @{}
    foreach ($t in $tokens) { $tokSet[$t] = $true }

    $results = New-Object System.Collections.ArrayList
    foreach ($intent in (DA $Rules 'intents')) {
        $score = 0.0
        $why = @()

        # requireAny: a hard gate. An intent whose patterns are necessarily
        # broad ("who do I contact about X") declares the vocabulary that must
        # be present, so it cannot win on sentence shape alone.
        $req = @(DA $intent 'requireAny')
        if ($req.Count) {
            $ok = $false
            foreach ($r in $req) {
                if (Test-ContainsPhrase $Norm ([string]$r)) { $ok = $true; break }
            }
            if (-not $ok) {
                [void]$results.Add([pscustomobject]@{
                    Id = [string](D $intent 'id'); Resolver = [string](D $intent 'resolver')
                    Priority = [double](D $intent 'priority'); Score = 0.0; Why = @('gated')
                })
                continue
            }
        }

        $kw = D $intent 'keywords'
        if ($kw) {
            foreach ($k in @($kw.Keys)) {
                $w = [double](D $kw $k)
                if ($k -match '\s') {
                    if (Test-ContainsPhrase $Norm $k) { $score += $w; $why += $k }
                } elseif ($tokSet.ContainsKey($k)) {
                    $score += $w; $why += $k
                }
            }
        }
        foreach ($p in (DA $intent 'patterns')) {
            try {
                if ([regex]::IsMatch($Norm, [string]$p)) { $score += 8.0; $why += 'pattern' }
            } catch { }
        }

        [void]$results.Add([pscustomobject]@{
            Id       = [string](D $intent 'id')
            Resolver = [string](D $intent 'resolver')
            Priority = [double](D $intent 'priority')
            Score    = $score
            Why      = $why
        })
    }
    return @($results | Sort-Stable @{Expression='Score';Descending=$true}, @{Expression='Priority';Descending=$true})
}

# ================================================================ calendar lookup

# The kinds of entry that make a calendar a school calendar rather than a list
# of events.
$script:ScheduleKinds = @('closed', 'break', 'early_dismissal', 'single_session',
                          'delayed_opening', 'no_school_students', 'first_day', 'last_day')

# The kinds that say there is no school. A calendar without one of them has not
# said which days are off, so it cannot say that the others are not.
$script:OffKinds = @('closed', 'break', 'no_school_students')

function Get-CalendarOn {
    <#
      Calendar entries covering $Date that apply to $School (or district-wide).
      Entries are inclusive of endDate - the ingest step already converted
      iCal's exclusive DTEND.
    #>
    param(
        [Parameter(Mandatory)] $Pack,
        [Parameter(Mandatory)][datetime] $Date,
        $School
    )
    $sid = if ($School) { [string](D $School 'id') } else { '' }
    $out = New-Object System.Collections.ArrayList
    # Dates written yyyy-MM-dd sort as text, which is far quicker than
    # reading each one.
    $key = $Date.ToString('yyyy-MM-dd')
    foreach ($e in (DA $Pack 'calendar')) {
        $s = [string](D $e 'date')
        if (-not $s) { continue }
        $en = [string](D $e 'endDate')
        if (-not $en) { $en = $s }
        if ([string]::CompareOrdinal($key, $s) -lt 0 -or [string]::CompareOrdinal($key, $en) -gt 0) { continue }

        $scope = [string](D $e 'scope')
        if ($scope -eq 'district') { [void]$out.Add($e); continue }
        if (-not $sid) { continue }
        if ((DA $e 'schoolIds') -contains $sid) { [void]$out.Add($e) }
    }
    return $out.ToArray()
}

function Parse-PackDate {
    param([string] $S)
    if (-not $S) { return $null }
    [datetime] $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($S, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::None, [ref]$d)) { return $d.Date }
    return $null
}

function Get-AlertOn {
    <#
      The most recently posted live alert covering $Date, or $null.
      Closure outranks delayed opening outranks early dismissal, so a day with
      both a delay and then a closure reads as closed.

      A district alert applies to everyone. A school's own alert applies only
      to that school - Lincoln losing heat is not a district closing, and must
      not answer "is there school tomorrow" for a Woodbrook parent.
    #>
    param([Parameter(Mandatory)] $Pack, [Parameter(Mandatory)][datetime] $Date, $School)

    $sid = if ($School) { [string](D $School 'id') } else { '' }
    # 'check' is a post nobody could be sure of, and 'open' one that says
    # school is on; a definite closing beats both.
    $rank = @{ 'closed' = 5; 'delayed_opening' = 4; 'early_dismissal' = 3; 'check' = 2; 'open' = 1 }
    $best = $null; $bestRank = 0; $bestPosted = [datetime]::MinValue

    foreach ($a in (DA $Pack 'alerts')) {
        $d = Parse-PackDate ([string](D $a 'date'))
        if (-not $d -or $d -ne $Date.Date) { continue }

        $asid = [string](D $a 'schoolId')
        if ($asid -and $asid -ne $sid) { continue }

        $k = [string](D $a 'kind')
        $r = if ($rank.ContainsKey($k)) { $rank[$k] } else { 0 }
        if ($r -eq 0) { continue }

        [datetime] $posted = [datetime]::MinValue
        [void][datetime]::TryParse([string](D $a 'postedAt'), [ref]$posted)

        if ($r -gt $bestRank -or ($r -eq $bestRank -and $posted -gt $bestPosted)) {
            $best = $a; $bestRank = $r; $bestPosted = $posted
        }
    }

    # Closed at two o'clock, "two-hour delay" at seven, and not a word about
    # the closing. The later post is probably the right one, but "probably" is
    # not enough to send a child out of the door. Nor is a delay at seven in
    # the evening, with "we are now closed" at five the next morning.
    $bk = if ($best) { [string](D $best 'kind') } else { '' }
    if ($bk -in @('closed', 'delayed_opening', 'early_dismissal')) {
        $later = $null; $laterAt = $bestPosted
        foreach ($a in (DA $Pack 'alerts')) {
            $k = [string](D $a 'kind'); $asid = [string](D $a 'schoolId')
            if ([string](D $a 'date') -ne [string](D $best 'date')) { continue }
            if ($asid -and $asid -ne $sid) { continue }
            if ($asid -ne [string](D $best 'schoolId') -and $asid -ne $sid) { continue }
            $counts = if ($bk -eq 'closed') { $k -in @('delayed_opening', 'early_dismissal') -or ($k -eq 'check' -and (D $a 'undo')) }
                      else { $k -eq 'check' -and -not (D $a 'about') }
            if (-not $counts) { continue }
            [datetime] $posted = [datetime]::MinValue
            [void][datetime]::TryParse([string](D $a 'postedAt'), [ref]$posted)
            if ($posted -gt $laterAt) { $later = $a; $laterAt = $posted }
        }
        if ($later) {
            return @{ kind = 'check'; date = [string](D $later 'date'); postedAt = [string](D $later 'postedAt')
                      text = [string](D $later 'text'); schoolId = [string](D $later 'schoolId'); undo = [bool](D $later 'undo') }
        }
    }
    return $best
}

$script:ScheduleFor = $null
$script:Schedule = $null

function Get-ScheduleInfo {
    <#
      Who the calendar can speak for.

      District   the district itself lists days off, so it speaks for every school
      Schools    the schools that list their own, each for itself and no other

      Where the days off are published school by school, a school's calendar
      says nothing about the school down the road.
    #>
    param([Parameter(Mandatory)] $Pack)
    $cal = D $Pack 'calendar'
    if ($null -ne $script:ScheduleFor -and [object]::ReferenceEquals($script:ScheduleFor, $cal)) { return $script:Schedule }
    $perSchool = [bool](D $Pack 'perSchool')
    $district = $false; $schools = @{}
    foreach ($e in (DA $Pack 'calendar')) {
        if ($script:OffKinds -notcontains [string](D $e 'kind')) { continue }
        if ([string](D $e 'scope') -ne 'district') { foreach ($id in (DA $e 'schoolIds')) { $schools[[string]$id] = $true } }
        elseif (-not $perSchool) { $district = $true }
        else { foreach ($sc in (DA $Pack 'schools')) { $schools[[string](D $sc 'id')] = $true } }
    }
    $script:ScheduleFor = $cal
    $script:Schedule = [pscustomobject]@{ District = $district; Schools = $schools
                                          Publishes = ($district -or $schools.Count -gt 0); Spans = @{}; Seasons = @{} }
    return $script:Schedule
}

function Test-SpeaksFor {
    <# Whether an entry counts for this school, or for the district when none is named. #>
    param($Entry, $School, $Info)
    if ([string](D $Entry 'scope') -eq 'district') { return $true }
    # Published school by school: with no school named, every one of them.
    if (-not $School) { return (-not $Info.District) }
    return (@(DA $Entry 'schoolIds') -contains [string](D $School 'id'))
}

function Get-SchoolYearSpan {
    <#
      The first and last days the calendar can speak for. An event counts up
      to the day it starts: "online registration" listed until 2099 says
      nothing about 2099.
    #>
    param([Parameter(Mandatory)] $Pack, $School)
    $info = Get-ScheduleInfo -Pack $Pack
    if ($info.District) { $School = $null }
    $key = if ($School) { [string](D $School 'id') } else { '' }
    if ($info.Spans.ContainsKey($key)) { return $info.Spans[$key] }
    $min = $null; $max = $null
    foreach ($e in (DA $Pack 'calendar')) {
        if ((D $e 'unlisted') -or -not (Test-SpeaksFor $e $School $info)) { continue }
        $s = Parse-PackDate ([string](D $e 'date'))
        if (-not $s) { continue }
        $en = $null
        if ($script:ScheduleKinds -contains [string](D $e 'kind')) { $en = Parse-PackDate ([string](D $e 'endDate')) }
        if (-not $en) { $en = $s }
        if (-not $min -or $s -lt $min) { $min = $s }
        if (-not $max -or $en -gt $max) { $max = $en }
    }
    # A district read live has nothing from before the day it was read, and
    # "yes, open" about a holiday last month is as wrong as one about next
    # month. So the calendar speaks from its first entry, or the day it was
    # made if that is earlier.
    $made = [string](D $Pack 'generatedAt')
    [datetimeoffset] $at = [datetimeoffset]::MinValue
    if ($min -and $made -and [datetimeoffset]::TryParse($made, [cultureinfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$at)) {
        $day = $at.ToOffset([timespan]::FromHours(-5)).Date
        if ($day -lt $min) { $min = $day }
    }
    # What a feed read for the first time could not know: see web/district.js.
    $since = Parse-PackDate ([string](D $Pack 'since'))
    if ($min -and $since -and $since -gt $min) { $min = $since }
    $info.Spans[$key] = [pscustomobject]@{ Start = $min; End = $max }
    return $info.Spans[$key]
}

$script:Few = '(?:seniors?|juniors?|freshm[ae]n|sophomores?|grades?\s+(?:pre-?k|k|\d+)(?!\s*(?:-|\u2013|to|through)\s*\d)|\d+(?:st|nd|rd|th)|kindergarten\w*|pre-?k\w*|preschool\w*|new\s+students?|elementary|middle|high)'
# "Last Day of School for Seniors" is not the last day of school. "Last Day of
# School - 8th Grade Graduation" is, and so is "First Day of School for Grades
# 1-12".
$script:FewLast = '\b' + $script:Few + '\b.*\blast\b|\b(?:for|only)\b.*\b' + $script:Few + '\b|\b' + $script:Few + '\s+only\b'
$script:NotTheYear = '\b(before|after|until|camp|program|summer (school|session|program|classes)|esy|extended|adult|evening|night|dance|music|religious|driver\w*|ged|esl)\b|\b(school|classes) (lunch(es)?|pictures?|photos?|library|store|spirit|supplies)\b'

function Get-YearEdge {
    <#
      An entry that is one end of the school year: 'first' or 'last', with
      '-some' when it is only for some of the students, or ''. By its title:
      "Last Day of School - Early Dismissal" is an early dismissal by kind,
      and still the last day. And only at the time of year for it.
    #>
    param($Entry)
    $t = [string](D $Entry 'title'); $k = [string](D $Entry 'kind'); $m = [int]([string](D $Entry 'date')).Substring(5, 2)
    if ($m -lt 4 -or $m -gt 10 -or $t -match $script:NotTheYear) { return '' }
    if ($m -ge 7 -and ($k -eq 'first_day' -or $t -match '\bfirst\s+(student\s+)?day\s+(of\s+(the\s+)?(school|classes)|for\s+(all\s+)?students)\b|^\W*schools?\s+opens?\W*$')) {
        if ($t -match "\b$($script:Few)\b") { return 'first-some' }
        return 'first'
    }
    if ($m -le 7 -and ($k -eq 'last_day' -or $t -match '\blast\s+(student\s+)?day\s+(of\s+(the\s+)?(school|classes)|for\s+(all\s+)?students)\b|\bsummer\s+(break|vacation|recess)\b')) {
        if ($t -match $script:FewLast) { return 'last-some' }
        return 'last'
    }
    return ''
}

function Get-OutOfSeason {
    <#
      Why a weekday falls outside the school year, or ''. A board meeting in
      July does not make July a month with school in it, and one in late June
      does not say that school is still in.
    #>
    param($Pack, [datetime] $Date, $School)
    $info = Get-ScheduleInfo -Pack $Pack
    $y = if ($Date.Month -ge 7) { $Date.Year } else { $Date.Year - 1 }
    $id = '{0}|{1}' -f $y, $(if ($School) { [string](D $School 'id') } else { '' })
    if (-not $info.Seasons.ContainsKey($id)) {
        # Some is the first day that is anybody's, Sure the last one in spring
        # that the calendar says anything about.
        $s = @{ First = ''; Some = ''; Last = ''; Sure = "$($y + 1)-05-25"; Begun = '' }
        $before = { param($a, $b) [string]::CompareOrdinal($a, $b) -lt 0 }
        $to = "$($y + 1)-06-30"
        foreach ($e in (DA $Pack 'calendar')) {
            $d = [string](D $e 'date')
            if ((& $before $d "$y-07-01") -or (& $before $to $d) -or -not (Test-SpeaksFor $e $School $info)) { continue }
            $en = [string](D $e 'endDate'); if (-not $en) { $en = $d }
            if ($script:ScheduleKinds -contains [string](D $e 'kind') -and (& $before $s.Sure $en) -and -not (& $before $to $en)) { $s.Sure = $en }
            # A half day is a day with school. Labor Day says nothing.
            if ([string](D $e 'kind') -in @('early_dismissal', 'single_session', 'delayed_opening') -and (-not $s.Begun -or (& $before $d $s.Begun))) { $s.Begun = $d }
            $edge = Get-YearEdge $e
            if (-not $edge) { continue }
            if ($edge -eq 'first' -and (-not $s.First -or (& $before $d $s.First))) { $s.First = $d }
            if ($edge -like 'first*' -and (-not $s.Some -or (& $before $d $s.Some))) { $s.Some = $d }
            if ($edge -eq 'last' -and (& $before $s.Last $en)) { $s.Last = $(if ([string](D $e 'title') -match '\bsummer\b') { $d } else { $en }) }
        }
        $info.Seasons[$id] = $s
    }
    $s = $info.Seasons[$id]
    $key = $Date.ToString('yyyy-MM-dd')
    if ($s.Last -and [string]::CompareOrdinal($key, $s.Last) -gt 0) { return 'after the last day of school' }
    if ($s.Some -and [string]::CompareOrdinal($key, $s.Some) -lt 0) { return 'before the first day of school' }
    if ($s.First -and [string]::CompareOrdinal($key, $s.First) -lt 0) { return 'before the first day of school for everybody' }
    if (-not $s.Some -and $Date.Month -eq 9 -and $Date.Day -le 10 -and (-not $s.Begun -or [string]::CompareOrdinal($key, $s.Begun) -lt 0)) { return 'early in September, and the calendar lists no first day of school' }
    if (-not $s.Some -and $Date.Month -in @(7, 8)) { return 'in the summer, and the calendar lists no first day of school yet' }
    if (-not $s.Last -and [string]::CompareOrdinal($key, $s.Sure) -gt 0) { return 'late in the school year, and the calendar lists no last day of school' }
    return ''
}

function Join-Names {
    param([string[]] $Names)
    if ($Names.Count -gt 3) { return '{0}, {1} and {2} other schools' -f $Names[0], $Names[1], ($Names.Count - 2) }
    if ($Names.Count -gt 1) { return ($Names[0..($Names.Count - 2)] -join ', ') + ' and ' + $Names[-1] }
    return $Names[0]
}

function Get-ClosedElsewhere {
    <#
      Most of the other schools closed, on a day that neither the district nor
      this one says anything about. A closing for the whole district looks
      like that, and so does one that has nothing to do with this school, so
      it is neither "closed" nor "open". One or two out of many is theirs
      alone, and $null.
    #>
    param($Pack, [datetime] $Date, $School, $Info)
    $key = $Date.ToString('yyyy-MM-dd'); $off = @{}; $entry = $null
    foreach ($e in (DA $Pack 'calendar')) {
        if ([string](D $e 'kind') -notin $script:OffKinds -or [string](D $e 'scope') -eq 'district') { continue }
        $end = [string](D $e 'endDate'); if (-not $end) { $end = [string](D $e 'date') }
        if ([string]::CompareOrdinal($key, [string](D $e 'date')) -lt 0 -or [string]::CompareOrdinal($key, $end) -gt 0) { continue }
        foreach ($id in (DA $e 'schoolIds')) { $off[[string]$id] = $true }
        if (-not $entry) { $entry = $e }
    }
    $mine = if ($School) { [string](D $School 'id') } else { '' }
    if ($mine) { $off.Remove($mine) }
    $all = @(DA $Pack 'schools')
    $names = @(foreach ($sc in $all) {
        if (-not $off.ContainsKey([string](D $sc 'id'))) { continue }
        $n = [string](D $sc 'shortName'); if ($n) { $n } else { [string](D $sc 'name') }
    })
    # Where the district lists days off itself, its silence counts for
    # something, and it takes most of its schools to outweigh it.
    $known = @($all | Where-Object { ($Info.District -or $Info.Schools.ContainsKey([string](D $_ 'id'))) -and [string](D $_ 'id') -ne $mine }).Count
    if (-not $names.Count -or $names.Count * 2 -lt $known -or ($names.Count -lt 2 -and ($known -gt 1 -or $Info.District))) { return $null }
    # No school named, and every one of them is closed.
    if (-not $School -and $names.Count -eq $all.Count) { return New-DayKind 'closed' ([string](D $entry 'title')) $entry }
    return New-DayKind 'check' ([string](D $entry 'title')) $entry (Join-Names $names)
}

function New-DayKind {
    param([string] $Kind, [string] $Reason = '', $Entry = $null, [string] $Elsewhere = '', $Alert = $null, [string] $Also = '')
    return [pscustomobject]@{ Kind = $Kind; Reason = $Reason; Entry = $Entry; Alert = $Alert; Elsewhere = $Elsewhere; Also = $Also }
}

function Get-DayKind {
    <#
      What sort of school day is $Date?
        closed | early_dismissal | delayed_opening | regular | weekend | unknown
      or check: something on the calendar or in the feed may mean no school, and
      the app cannot tell. It says so. A wrong "open" sends a child to a locked
      building.
      Reason carries the calendar title so answers can say *why*.
    #>
    param([Parameter(Mandatory)] $Pack, [Parameter(Mandatory)][datetime] $Date, $School)

    if ([int]$Date.DayOfWeek -eq 0 -or [int]$Date.DayOfWeek -eq 6) {
        return New-DayKind 'weekend' '' $null
    }

    # A live alert outranks the published calendar: a snow closing is exactly
    # the case where the calendar says "normal full day" and is wrong.
    $alert = Get-AlertOn -Pack $Pack -Date $Date -School $School
    if ($alert) {
        $k = [string](D $alert 'kind')
        $reason = [string](D $alert 'text')
        if ($reason.Length -gt 160) { $reason = $reason.Substring(0, 157) + '...' }
        $mapped = switch ($k) {
            'closed'          { 'closed' }
            'delayed_opening' { 'delayed_opening' }
            'early_dismissal' { 'early_dismissal' }
            'check'           { 'check' }
            'open'            { 'open' }
            default           { '' }
        }
        if ($mapped -and $mapped -ne 'closed') {
            $cal = Get-CalendarDayKind -Pack $Pack -Date $Date -School $School
            $off = $cal.Kind -eq 'closed' -and $cal.Entry
            # "March 4 is a Single Session Day", on the district's feed, and the
            # calendar has it for the elementary schools only.
            $said = [string](D $alert 'full'); if (-not $said) { $said = [string](D $alert 'text') }
            if ($mapped -eq 'early_dismissal' -and -not [string](D $alert 'schoolId') -and $cal.Kind -eq 'regular' -and
                $said -notmatch '\ball (?:of )?(?:(?:our|the|edison|district|township|public) )*(?:schools|students)\b|\bdistrict-?\s?wide\b') {
                $key = $Date.ToString('yyyy-MM-dd')
                foreach ($e in (DA $Pack 'calendar')) {
                    if ([string](D $e 'scope') -eq 'district' -or [string](D $e 'kind') -notin @('early_dismissal', 'single_session')) { continue }
                    $end = [string](D $e 'endDate'); if (-not $end) { $end = [string](D $e 'date') }
                    if ([string]::CompareOrdinal([string](D $e 'date'), $key) -le 0 -and [string]::CompareOrdinal($end, $key) -ge 0) { return New-DayKind 'check' $reason $null -Alert $alert }
                }
            }
            # "Schools will reopen on Thursday", and Thursday is a half day.
            if ($mapped -eq 'open' -and (D $alert 'again') -and $cal.Kind -in @('early_dismissal', 'delayed_opening')) { return $cal }
            if ($mapped -eq 'check') {
                # "Offices will be closed Monday", on a holiday: still a day
                # off. And "elementary schools dismiss early on Thursday" is no
                # news on a day the calendar already has that way, school by
                # school.
                if ($off -and -not (D $alert 'undo')) { return $cal }
                $about = [string](D $alert 'about')
                if ($about) {
                    $same = switch ($about) { 'early_dismissal' { @('early_dismissal', 'single_session') } 'closed' { $script:OffKinds } default { @($about) } }
                    $key = $Date.ToString('yyyy-MM-dd')
                    foreach ($e in (DA $Pack 'calendar')) {
                        if ($same -notcontains [string](D $e 'kind')) { continue }
                        $end = [string](D $e 'endDate'); if (-not $end) { $end = [string](D $e 'date') }
                        if ([string]::CompareOrdinal([string](D $e 'date'), $key) -le 0 -and [string]::CompareOrdinal($end, $key) -ge 0) { return $cal }
                    }
                }
            } elseif ($mapped -eq 'open') {
                # "Schools will be open Monday" on a Monday the calendar has
                # off, or a delay on one: a make-up day, or a post about
                # something else. Not for the app to settle.
                if ($cal.Kind -in @('regular', 'unknown') -or $cal.Elsewhere) {
                    return New-DayKind 'regular' '' $null -Alert $alert
                }
                $mapped = 'check'
            } elseif ($off) { $mapped = 'check' }
            else {
                # A two-hour delay in the morning, "now dismissing early at 1"
                # by noon. Or a delay on a day that was a half day already.
                $pair = if ($mapped -eq 'delayed_opening') { 'early_dismissal' } else { 'delayed_opening' }
                $key = $Date.ToString('yyyy-MM-dd'); $sid = if ($School) { [string](D $School 'id') } else { '' }
                $two = @(DA $Pack 'alerts' | Where-Object { $_ -and [string](D $_ 'kind') -eq $pair -and [string](D $_ 'date') -eq $key -and
                    (-not [string](D $_ 'schoolId') -or ($sid -and [string](D $_ 'schoolId') -eq $sid)) } |
                    Sort-Stable { [string](D $_ 'postedAt') } -Descending)
                if ($two.Count) { return New-DayKind $mapped "$(Add-TerminalPeriod $reason) Also: $([string](D $two[0] 'text'))" $null -Alert $alert -Also $pair }
                if ($cal.Kind -eq $pair) { return New-DayKind $mapped "$(Add-TerminalPeriod $reason) The calendar also lists `"$($cal.Reason)`" that day" $null -Alert $alert -Also $pair }
            }
        }
        if ($mapped) {
            return New-DayKind $mapped $reason $null -Alert $alert
        }
    }

    $cal = Get-CalendarDayKind -Pack $Pack -Date $Date -School $School
    if ($cal.Kind -in @('regular', 'early_dismissal', 'delayed_opening')) {
        $back = Get-NotBackYet -Pack $Pack -Date $Date -School $School
        if ($back) { return New-DayKind 'check' ([string](D $back 'text')) $null -Alert $back }
    }
    return $cal
}

function Get-NotBackYet {
    <#
      "Schools will reopen on Thursday", posted on the Tuesday they were closed.
      Nobody has said that Wednesday is off, and it is not a day to call open: it
      lies between a day off and the day they are back.
    #>
    param([Parameter(Mandatory)] $Pack, [Parameter(Mandatory)][datetime] $Date, $School)
    $sid = if ($School) { [string](D $School 'id') } else { '' }
    $key = $Date.ToString('yyyy-MM-dd'); $limit = $Date.AddDays(7).ToString('yyyy-MM-dd')
    foreach ($a in (DA $Pack 'alerts')) {
        if (-not $a -or [string](D $a 'kind') -ne 'open' -or -not (D $a 'again')) { continue }
        $on = [string](D $a 'date'); $whose = [string](D $a 'schoolId')
        if ([string]::CompareOrdinal($on, $key) -le 0 -or [string]::CompareOrdinal($on, $limit) -gt 0 -or ($whose -and $whose -ne $sid)) { continue }
        # The last school day before the post went up, or the day it did.
        $at = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse([string](D $a 'postedAt'), [ref]$at)) { continue }
        $from = $at.Date
        while ([int]$from.DayOfWeek % 6 -eq 0) { $from = $from.AddDays(-1) }
        for ($d = $Date.Date.AddDays(-1); $d -ge $from; $d = $d.AddDays(-1)) {
            if ([int]$d.DayOfWeek % 6 -eq 0) { continue }
            $al = Get-AlertOn -Pack $Pack -Date $d -School $School
            $k = if ($al) { [string](D $al 'kind') } else { (Get-CalendarDayKind -Pack $Pack -Date $d -School $School).Kind }
            if ($k -eq 'closed') { return $a }
        }
    }
    return $null
}

$script:OpenDayRule = $null
function Test-OpenDayTitle {
    <# "Make-Up Day - School in Session": see openDay in the rules. #>
    param([string] $Title)
    if ($null -eq $script:OpenDayRule) {
        $file = Join-Path (Split-Path $PSScriptRoot -Parent) 'ingest/rules/intents.json'
        $m = [regex]::Match([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8), '"openDay":\s*"((?:[^"\\]|\\.)*)"')
        $script:OpenDayRule = $m.Groups[1].Value -replace '\\\\', '\'
    }
    return $script:OpenDayRule -and $Title -match $script:OpenDayRule
}

function Get-CalendarDayKind {
    <# What the published calendar alone says about a weekday. #>
    param([Parameter(Mandatory)] $Pack, [Parameter(Mandatory)][datetime] $Date, $School)

    $entries = Get-CalendarOn -Pack $Pack -Date $Date -School $School
    # Closure beats a shortened day: if both are listed, there is no school.
    $entries = @($entries)
    $at = -1
    foreach ($kinds in @(@('closed', 'break'), @(,'no_school_students'))) {
        for ($i = 0; $i -lt $entries.Count -and $at -lt 0; $i++) { if ([string](D $entries[$i] 'kind') -in $kinds) { $at = $i } }
    }
    if ($at -ge 0) {
        # "Spring Break", and on its first day "Snow Make-Up Day - School in
        # Session". Or "Early Dismissal" on the day that "Winter Break" begins.
        $e = $entries[$at]; $other = $null
        for ($i = 0; $i -lt $entries.Count -and -not $other; $i++) {
            $raw = [string](D $entries[$i] 'rawTitle'); if (-not $raw) { $raw = [string](D $entries[$i] 'title') }
            if ($i -ne $at -and (Test-OpenDayTitle $raw)) { $other = $entries[$i] }
        }
        if (-not $other -and [string](D $e 'kind') -eq 'break' -and [string](D $e 'date') -eq $Date.ToString('yyyy-MM-dd')) {
            $other = @($entries | Where-Object { [string](D $_ 'kind') -in @('early_dismissal', 'single_session') -and [string](D $_ 'scope') -eq [string](D $e 'scope') }) | Select-Object -First 1
        }
        if ($other) { return New-DayKind 'check' ('{0}. Also listed: {1}' -f [string](D $e 'title'), [string](D $other 'title')) $e }
        return New-DayKind 'closed' ([string](D $e 'title')) $e
    }
    foreach ($e in $entries) {
        $k = [string](D $e 'kind')
        if ($k -in @('early_dismissal', 'single_session')) {
            return New-DayKind 'early_dismissal' ([string](D $e 'title')) $e
        }
    }
    foreach ($e in $entries) {
        if ([string](D $e 'kind') -eq 'delayed_opening') {
            return New-DayKind 'delayed_opening' ([string](D $e 'title')) $e
        }
    }
    # "Snow Make-Up Day - School in Session" may be a day off or not. Where that
    # is all there is, it says that there is school.
    $unsure = @($entries | Where-Object {
        $raw = [string](D $_ 'rawTitle'); if (-not $raw) { $raw = [string](D $_ 'title') }
        [string](D $_ 'kind') -eq 'check' -and -not (Test-OpenDayTitle $raw) }).Count -gt 0
    foreach ($e in $entries) {
        if ($unsure -and [string](D $e 'kind') -eq 'check') {
            return New-DayKind 'check' ([string](D $e 'title')) $e
        }
    }

    # Nothing is listed. That means a normal day only where somebody lists the
    # days that are not.
    $info = Get-ScheduleInfo -Pack $Pack
    $sid = if ($School) { [string](D $School 'id') } else { '' }
    if (-not $info.Publishes) { return New-DayKind 'unknown' 'no school-day calendar is published' }
    $others = Get-ClosedElsewhere -Pack $Pack -Date $Date -School $School -Info $info
    if ($others) { return $others }
    if (-not $info.District) {
        if ($School -and -not $info.Schools.ContainsKey($sid)) {
            return New-DayKind 'unknown' "this school's calendar lists no days off"
        }
        if (-not $School -and @(DA $Pack 'schools' | Where-Object { -not $info.Schools.ContainsKey([string](D $_ 'id')) }).Count) {
            return New-DayKind 'unknown' 'each school publishes its own days off, so choose your school in Settings'
        }
    }
    if ($sid -and @(DA $Pack 'unread') -contains $sid) {
        return New-DayKind 'unknown' "this school's own calendar could not be read"
    }

    $span = Get-SchoolYearSpan -Pack $Pack -School $School
    if ($span.Start -and $span.End) {
        # Summer / outside the published year: say so rather than guess "open".
        if ($Date -gt $span.End) { return New-DayKind 'unknown' 'after the published school year' }
        if ($Date -lt $span.Start) { return New-DayKind 'unknown' 'before my calendar starts' }
    }
    $season = Get-OutOfSeason -Pack $Pack -Date $Date -School $School
    if ($season) { return New-DayKind 'unknown' $season }
    return New-DayKind 'regular'
}

$script:OpenKinds = @('regular', 'early_dismissal', 'delayed_opening')

function Get-NextOpenDay {
    <#
      The next day students are in school, from $From on, and the weekdays off
      that were passed over on the way. $null when the calendar runs out.
    #>
    param($Pack, [datetime] $From, $School)
    $off = @()
    for ($i = 0; $i -lt 150; $i++) {
        $d = $From.Date.AddDays($i)
        $dk = Get-DayKind -Pack $Pack -Date $d -School $School
        if ($dk.Kind -eq 'unknown') { return $null }
        if ($script:OpenKinds -contains $dk.Kind) { return [pscustomobject]@{ Date = $d; Info = $dk; Off = @($off) } }
        if ($dk.Kind -ne 'weekend') { $off += [pscustomobject]@{ Date = $d; Info = $dk } }
    }
    return $null
}

function Get-SomeSchools {
    <#
      A question that names no school, on a day that is different at some of
      them. Conference half days are the usual one: every elementary school
      goes home early and the high schools do not.

      Info when the question names a level and the whole of it agrees; Note and
      Lines when only some schools differ.
    #>
    param($Pack, [datetime] $Date, $Ctx)
    $none = [pscustomobject]@{ Info = $null; Note = ''; Lines = '' }
    if ($Ctx.School) { return $none }

    # Most days nothing is listed for one school alone, and asking all twenty
    # what sort of day it is takes a while.
    $key = $Date.ToString('yyyy-MM-dd')
    $any = $false
    foreach ($e in (DA $Pack 'calendar')) {
        if ([string](D $e 'scope') -eq 'district' -or ($script:ScheduleKinds + 'check') -notcontains [string](D $e 'kind')) { continue }
        $end = [string](D $e 'endDate'); if (-not $end) { $end = [string](D $e 'date') }
        if ([string]::CompareOrdinal([string](D $e 'date'), $key) -le 0 -and [string]::CompareOrdinal($end, $key) -ge 0) { $any = $true; break }
    }
    if (-not $any) {
        foreach ($a in (DA $Pack 'alerts')) { if ([string](D $a 'date') -eq $key -and [string](D $a 'schoolId')) { $any = $true; break } }
    }
    if (-not $any) { return $none }

    $all = @(DA $Pack 'schools')
    $odd = @(foreach ($s in $all) {
        $dk = Get-DayKind -Pack $Pack -Date $Date -School $s
        if ($dk.Kind -in @('closed', 'early_dismissal', 'delayed_opening', 'check')) {
            [pscustomobject]@{ S = $s; Level = [string](D $s 'level'); Info = $dk }
        }
    })
    if (-not $odd.Count) { return $none }
    if ($Ctx.Level) {
        $mine = @($all | Where-Object { [string](D $_ 'level') -eq $Ctx.Level })
        $hit = @($odd | Where-Object { $_.Level -eq $Ctx.Level })
        if (-not $hit.Count) { return $none }
        if ($hit.Count -eq $mine.Count -and -not @($hit | Where-Object { $_.Info.Kind -ne $hit[0].Info.Kind }).Count) {
            return [pscustomobject]@{ Info = $hit[0].Info; Note = ''; Lines = '' }
        }
    }
    $labels = (Get-DistrictInfo $Pack).LevelLabels
    $lines = @()
    foreach ($k in @('closed', 'delayed_opening', 'early_dismissal', 'check')) {
        $those = @($odd | Where-Object { $_.Info.Kind -eq $k })
        if (-not $those.Count) { continue }
        $names = @()
        foreach ($lvl in ($those | ForEach-Object { $_.Level } | Select-Object -Unique)) {
            $here = @($those | Where-Object { $_.Level -eq $lvl })
            if ($here.Count -eq @($all | Where-Object { [string](D $_ 'level') -eq $lvl }).Count) { $names += (Get-LevelLabel $lvl $labels) }
            else {
                foreach ($x in $here) {
                    $sn = [string](D $x.S 'shortName'); if (-not $sn) { $sn = [string](D $x.S 'name') }
                    $names += $sn
                }
            }
        }
        $word = switch ($k) { 'closed' { 'Closed' } 'delayed_opening' { 'Delayed opening' } 'check' { 'Check with the district' } default { 'Early dismissal' } }
        $lines += $(if ($names -join '') { '{0}: {1}.' -f $word, ($names -join ', ') } else { "$word at one of them." })
    }
    $joined = $lines -join ' '
    return [pscustomobject]@{ Info = $null; Note = "`nNot every school is the same that day. " + $joined; Lines = $joined }
}

# ================================================================ bells

function Get-BellsForLevel {
    param([Parameter(Mandatory)] $Pack, [string] $Level)
    $out = @()
    foreach ($b in (DA $Pack 'bells')) {
        if ($Level -and [string](D $b 'level') -ne $Level) { continue }
        $out += $b
    }
    return $out
}

function Format-Time12 {
    param([string] $Hhmm)
    if (-not $Hhmm -or $Hhmm -notmatch '^(\d{1,2}):(\d{2})$') { return $Hhmm }
    $h = [int]$Matches[1]; $m = [int]$Matches[2]
    $ap = if ($h -ge 12) { 'PM' } else { 'AM' }
    $h12 = $h % 12; if ($h12 -eq 0) { $h12 = 12 }
    return ('{0}:{1:00} {2}' -f $h12, $m, $ap)
}

function Get-LevelLabel {
    <#
      Only the three groupings every district has are named here. Anything
      else - a preschool, an academy, a career centre - is the district's own
      word for it and travels in its information file, because no fixed list
      could hold every district's arrangements.
    #>
    param([string] $Level, $Labels)
    $own = [string](D $Labels $Level)
    if ($own) { return $own }
    switch ($Level) {
        'elementary' { 'Elementary schools' }
        'middle'     { 'Middle schools' }
        'high'       { 'High schools' }
        default      { (Get-Culture).TextInfo.ToTitleCase(($Level -replace '[_-]+', ' ')) }
    }
}

# ---------------------------------------------------------------- district

$script:DistrictCache    = $null
$script:DistrictCacheFor = $null

function Get-ShortDistrictName {
    <#
      "Edison Township Public Schools" -> "Edison". "Conroe ISD" -> "Conroe".
      Districts name themselves in half a dozen house styles; what a parent
      calls theirs is almost always the first distinctive word or two.
    #>
    param([string] $Name)
    if (-not $Name) { return '' }
    $s = $Name
    $s = [regex]::Replace($s, '\b(independent|unified|consolidated|community|county|township|city|area|regional|local|joint|union|central|public|charter)\b', ' ', 'IgnoreCase')
    $s = [regex]::Replace($s, '\b(school district|schools district|school system|schools|school|district|isd|usd|cusd|cisd|sd|psd|cs|academy|academies|corporation|corp)\b', ' ', 'IgnoreCase')
    $s = ($s -replace '\s+', ' ').Trim()
    if (-not $s) { $s = ($Name -replace '\s+', ' ').Trim() }
    return (@($s -split ' ' | Where-Object { $_ }) | Select-Object -First 2) -join ' '
}

function Get-DistrictInfo {
    <#
      Everything an answer needs to name and link the district it is about.

      These used to be literals pointing at Edison, scattered through every
      resolver. They come from the information file now, so the same engine
      answers for any district that runs the same website software.

      Cached against the pack it was built from: resolvers ask for this
      several times per answer, and rebuilding it each time is wasted work.
    #>
    param($Pack)
    if ($null -ne $script:DistrictCacheFor -and
        [object]::ReferenceEquals($script:DistrictCacheFor, $Pack)) {
        return $script:DistrictCache
    }

    $d    = D $Pack 'district'
    $site = ([string](D $d 'url')).TrimEnd('/')
    $pages = D $d 'pages'
    $page = {
        param([string] $Key, [string] $Fallback)
        $v = [string](D $pages $Key)
        if ($v) { return $v }
        if ($site) { return ($site + $Fallback) }
        return ''
    }

    $name = [string](D $d 'name')
    if (-not $name) { $name = 'the district' }
    $short = [string](D $d 'shortName')
    if (-not $short) { $short = Get-ShortDistrictName $name }

    $info = [pscustomobject]@{
        Name        = $name
        Short       = $(if ($short) { $short } else { 'the district' })
        AllSchools  = $(if ($short) { "$short schools" } else { 'schools in the district' })
        Site        = $site
        Calendar    = (& $page 'calendar' '/page/district-yearly-calendar/')
        Events      = (& $page 'events'   '/events/')
        Hours       = (& $page 'hours'    '/page/school-hours/')
        Feed        = (& $page 'feed'     '/live-feed/')
        LevelLabels = (D $d 'levelLabels')
        # The district's own name is noise when searching its pages, because
        # every page says it. Which words those are depends on the district.
        NameWords   = @(@($name.ToLowerInvariant() -split '[^a-z0-9]+') | Where-Object { $_.Length -gt 2 })
    }

    $script:DistrictCacheFor = $Pack
    $script:DistrictCache    = $info
    return $info
}

# ================================================================ fact retrieval

function Get-FactMatches {
    <#
      Lightweight BM25-ish retrieval. Title and tags are boosted because the
      district's page bodies are often short and the page NAME carries the
      topic ("Attendance", "Transportation").
    #>
    param(
        [Parameter(Mandatory)] $Pack,
        [string[]] $Terms,
        $School,
        [string[]] $RequireTags = @(),
        [int] $Top = 3
    )
    $facts = @(DA $Pack 'facts')
    if (-not $facts.Count -or -not @($Terms).Count) { return @() }

    $sid = if ($School) { [string](D $School 'id') } else { '' }

    # document frequency
    $df = @{}
    $docs = @()
    foreach ($f in $facts) {
        $title = ([string](D $f 'title')).ToLowerInvariant()
        $body  = ([string](D $f 'text')).ToLowerInvariant()
        $tags  = (@(DA $f 'tags') -join ' ').ToLowerInvariant()
        $bag = @{}
        foreach ($t in (Get-Tokens "$title $body $tags")) { $bag[$t] = 1 + $(if ($bag.ContainsKey($t)) { $bag[$t] } else { 0 }) }
        foreach ($t in @($bag.Keys)) { $df[$t] = 1 + $(if ($df.ContainsKey($t)) { $df[$t] } else { 0 }) }
        $docs += [pscustomobject]@{ Fact = $f; Title = $title; Body = $body; Tags = $tags; Bag = $bag }
    }
    $N = $docs.Count

    $scored = New-Object System.Collections.ArrayList
    foreach ($d in $docs) {
        if (@($RequireTags).Count) {
            $hit = $false
            foreach ($rt in $RequireTags) { if ($d.Tags -match [regex]::Escape($rt)) { $hit = $true; break } }
            if (-not $hit) { continue }
        }

        $score = 0.0
        foreach ($t in $Terms) {
            $tf = if ($d.Bag.ContainsKey($t)) { [double]$d.Bag[$t] } else { 0.0 }
            if ($tf -le 0) { continue }
            $n = if ($df.ContainsKey($t)) { [double]$df[$t] } else { 1.0 }
            $idf = [math]::Log(1.0 + ($N - $n + 0.5) / ($n + 0.5))
            $score += $idf * ($tf / ($tf + 1.5))
            if (Test-ContainsPhrase $d.Title $t) { $score += $idf * 1.2 }
            if (Test-ContainsPhrase $d.Tags  $t) { $score += $idf * 1.0 }
        }
        if ($score -le 0) { continue }

        # A question about one school is answered from that school's page or
        # from a district-wide one - never from a different school's. Lincoln
        # has no attendance page, and a mere score penalty let JMI's page win,
        # handing a Lincoln parent JMI's attendance email.
        $fsid = [string](D $d.Fact 'schoolId')
        if ($sid) {
            if ($fsid -eq $sid)   { $score *= 2.2 }
            elseif ($fsid -eq '') { $score *= 1.0 }
            else                  { continue }
        } elseif ($fsid -ne '') {
            $score *= 0.7
        }

        # Staff pages (payroll, certification, tuition reimbursement) are in
        # the pack so the app covers everything the district publishes, but a
        # parent's question should not be answered from one unless they clearly
        # asked about it. The query terms decide: if they overlap the page's
        # own title the penalty lifts.
        if ([string](D $d.Fact 'audience') -eq 'staff') {
            $deliberate = $false
            foreach ($t in $Terms) {
                if (Test-ContainsPhrase $d.Title $t) { $deliberate = $true; break }
            }
            if (-not $deliberate) { $score *= 0.2 }
        }

        [void]$scored.Add([pscustomobject]@{ Fact = $d.Fact; Score = $score })
    }
    return @($scored | Sort-Stable Score -Descending | Select-Object -First $Top)
}

function Get-FactExcerpt {
    <#
      Pulls the sentences that actually mention the query terms, so the answer
      is a few relevant lines rather than a whole page.
    #>
    param([Parameter(Mandatory)] $Fact, [string[]] $Terms, [int] $MaxChars = 420)
    $text = [string](D $Fact 'text')
    if (-not $text) { return '' }

    $lines = @($text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
    if (-not $lines.Count) { return '' }

    $scored = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $l = $lines[$i].ToLowerInvariant()
        $hits = 0
        foreach ($t in $Terms) { if (Test-ContainsPhrase $l $t) { $hits++ } }
        # Lines carrying a phone number or an action verb are worth keeping.
        if ($l -match '\d{3}[-.\s]\d{3}[-.\s]\d{4}') { $hits += 2 }
        if ($l -match '@[a-z0-9.\-]+\.[a-z]{2,}')    { $hits += 1 }
        $scored += [pscustomobject]@{ Index = $i; Hits = $hits; Line = $lines[$i] }
    }

    $keep = @($scored | Where-Object { $_.Hits -gt 0 } | Sort-Stable Hits -Descending | Select-Object -First 6)
    if (-not $keep.Count) { $keep = @($scored | Select-Object -First 4) }
    $ordered = @($keep | Sort-Stable Index)

    $sb = New-Object System.Text.StringBuilder
    foreach ($k in $ordered) {
        if ($sb.Length -gt 0) { [void]$sb.Append("`n") }
        if ($sb.Length + $k.Line.Length -gt $MaxChars) { break }
        [void]$sb.Append($k.Line)
    }
    $r = $sb.ToString()
    if (-not $r) { $r = $lines[0] }
    return $r
}

# ================================================================ formatting

function Add-TerminalPeriod {
    # Alert text is quoted verbatim from the district and often already ends
    # in punctuation; don't produce "December 10..".
    param([string] $S)
    if (-not $S) { return '' }
    $t = $S.TrimEnd()
    if ($t -match '[.!?]$') { return $t }
    return "$t."
}

function Format-DateLong {
    param([datetime] $D)
    return $D.ToString('dddd, MMMM d, yyyy', [cultureinfo]::GetCultureInfo('en-US'))
}

function Format-DateShort {
    param([datetime] $D)
    return $D.ToString('ddd, MMM d', [cultureinfo]::GetCultureInfo('en-US'))
}

function Format-DateRange {
    param([datetime] $S, [datetime] $E)
    if ($S -eq $E) { return (Format-DateLong $S) }
    $ci = [cultureinfo]::GetCultureInfo('en-US')
    if ($S.Year -eq $E.Year -and $S.Month -eq $E.Month) {
        return ('{0} {1}-{2}, {3}' -f $S.ToString('MMMM', $ci), $S.Day, $E.Day, $S.Year)
    }
    if ($S.Year -eq $E.Year) {
        return ('{0} - {1}, {2}' -f $S.ToString('MMMM d', $ci), $E.ToString('MMMM d', $ci), $S.Year)
    }
    return ('{0} - {1}' -f $S.ToString('MMMM d, yyyy', $ci), $E.ToString('MMMM d, yyyy', $ci))
}

function New-Answer {
    param(
        [string]   $Text,
        [string]   $Intent,
        [string[]] $Sources   = @(),
        [double]   $Confidence = 0.8,
        [string]   $SchoolId  = '',
        [string]   $Kind      = ''
    )
    return [pscustomobject]@{
        answer     = $Text
        intent     = $Intent
        kind       = $Kind
        sources    = @($Sources | Where-Object { $_ } | Select-Object -Unique)
        confidence = $Confidence
        schoolId   = $SchoolId
    }
}

# ================================================================ resolvers

function Test-AsksAboutSomeOtherDay {
    <#
      Did the question name a particular day that we failed to work out?

      "Is there school on christmas eve" used to answer "yes, open on Monday
      November 23" - the words were not understood, the date quietly fell back
      to today, and the answer was confidently wrong about a day the district
      is closed. Saying "I'm not sure which day you mean" is far better.
    #>
    param([string] $Norm, $Rules)
    foreach ($h in (DA $Rules 'dayHints')) {
        if ($Norm -match [regex]::Escape([string]$h)) { return $true }
    }
    return $false
}

# Is the question "how many of them are there?" rather than "is it one
# today?" - and does it span the year rather than a day?
#
# "How many early dismissal days are in this school year" used to score
# highest on day_schedule (on the words "early" and "dismissal"), find no
# date, quietly fall back to today and answer "Saturday, November 21, 2026 is
# a Saturday - no school." Confidently wrong, and about the wrong question.
# Counting and enumerating are never about a single day.
$script:CountingRe   = '(?<![a-z0-9])(how many|how much|how often|number of|count of)(?![a-z0-9])'
$script:SpanRe       = '(?<![a-z0-9])(this (school )?year|the (school )?year|whole year|rest of the|all year|left|remaining)(?![a-z0-9])'
$script:EnumerateRe  = '(?<![a-z0-9])(list|every|all the|all of the)(?![a-z0-9])'

# Resolvers that answer about one day. Any of these reached by a counting
# question is a routing mistake.
$script:OneDayResolvers = @('school_status', 'day_schedule', 'bell_times', 'fact_search')
$script:MultiDaySubject = '(?<![a-z0-9])(days? off|holidays?|closings?|closures?|no school|half days?|early dismissals?|single sessions?|late starts?|delayed openings?|snow days?)(?![a-z0-9])'

function Test-AsksForCount {
    param([string] $Norm)
    return [regex]::IsMatch($Norm, $script:CountingRe)
}

function Test-AsksForAll {
    param([string] $Norm)
    return ([regex]::IsMatch($Norm, $script:CountingRe) -or
            [regex]::IsMatch($Norm, $script:EnumerateRe) -or
            [regex]::IsMatch($Norm, $script:SpanRe))
}

function Test-PublishesSchoolSchedule {
    <#
      Whether this district publishes its school-day calendar at all.

      Plenty do not. They publish events - board meetings, job fairs,
      graduations - and keep term dates in a PDF elsewhere. Conroe ISD is
      one: 66 entries and not a closing, break or early dismissal among them.
      A sample of twelve districts suggested about half are like this.

      Without this, every weekday looks like a normal school day and "is
      there school tomorrow" is answered "yes, open" purely because the date
      is a Tuesday - a guess dressed as a fact, and wrong on exactly the
      holiday a parent needed it right.

      It never fires for a district ingested in full, which is the only kind
      this engine is pointed at. It is here so the three engines stay
      identical; they diverged once and it cost a day.
    #>
    param($Pack)
    return (Get-ScheduleInfo -Pack $Pack).Publishes
}

function Test-Announced {
    <# Whether anything has been announced, or is listed, about the day, or days, asked about. #>
    param($Pack, $Ctx)
    $from = if ($Ctx.Date) { $Ctx.Date.Start } else { $Ctx.Today.Date }
    $to = if ($Ctx.Date) { $Ctx.Date.End } else { $Ctx.Today.Date }
    $sid = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
    foreach ($e in (DA $Pack 'calendar')) {
        if ([string](D $e 'kind') -eq 'event') { continue }
        $end = [string](D $e 'endDate'); if (-not $end) { $end = [string](D $e 'date') }
        if ([string]::CompareOrdinal([string](D $e 'date'), $to.ToString('yyyy-MM-dd')) -le 0 -and [string]::CompareOrdinal($end, $from.ToString('yyyy-MM-dd')) -ge 0 -and
            ([string](D $e 'scope') -eq 'district' -or ($sid -and @(DA $e 'schoolIds') -contains $sid))) { return $true }
    }
    foreach ($a in (DA $Pack 'alerts')) {
        $d = Parse-PackDate ([string](D $a 'date'))
        if ($d -and $d -ge $from.Date -and $d -le $to.Date -and (Get-AlertOn -Pack $Pack -Date $d -School $Ctx.School)) { return $true }
    }
    return $false
}

function New-NoScheduleAnswer {
    param($Pack, [string] $Intent)
    $info = Get-DistrictInfo -Pack $Pack
    $t = ("{0} publishes events to its calendar but not its school-day schedule, " +
          "so I don't know its closings, breaks or early dismissals.") -f $info.Short
    if ($info.Calendar) {
        $t += "`n`nThose are usually on the district's own calendar page."
    }
    return New-Answer -Text $t -Intent $Intent -Kind 'no_schedule' -Confidence 0.6 `
                      -Sources @($info.Calendar, $info.Site)
}

function New-CheckAnswer {
    <# For a day that may be off: what was found, and where to make sure. #>
    param($DayKind, [datetime] $Date, $Pack, $School, [string] $Intent, $Sources)
    $label = if ($School) { [string](D $School 'name') } else { (Get-DistrictInfo $Pack).AllSchools }
    $t = "I can't tell whether {0} {1} open on {2}. " -f $label, $(if ($School) { 'is' } else { 'are' }), (Format-DateLong $Date)
    if ($DayKind.Alert) {
        $t += 'This announcement may be about that day: "{0}" Check with the district to be sure.' -f (Add-TerminalPeriod $DayKind.Reason)
    } elseif ($DayKind.Elsewhere) {
        $t += '{0} {1} "{2}" as a day off, and ' -f $DayKind.Elsewhere, $(if ($DayKind.Elsewhere -match ' and ') { 'list' } else { 'lists' }), $DayKind.Reason
        $t += $(if ($School) { "this school's own calendar doesn't mention it. Check with the school to be sure." }
                else { "not every school's calendar does. Choose your school in Settings, or check with the district." })
    } elseif ($DayKind.Entry -and (D $DayKind.Entry 'unlisted')) {
        $t += "It is $($DayKind.Reason), when most schools are off, and the calendar doesn't mention it. Check with the district to be sure."
    } else {
        $t += 'The calendar lists "{0}", which may be a day off. Check the district calendar to be sure.' -f $DayKind.Reason
    }
    return New-Answer -Text $t -Intent $Intent -Kind 'check' -Sources $Sources -Confidence 0.4
}

function New-UnknownDayAnswer {
    <# For a day outside the calendar the app has. #>
    param($DayKind, [datetime] $Date, [string] $Intent, $Sources)
    $t = "I don't have a calendar entry for {0} ({1}). Check the district calendar to be sure." -f (Format-DateLong $Date), $DayKind.Reason
    return New-Answer -Text $t -Intent $Intent -Kind 'unknown' -Sources $Sources -Confidence 0.4
}

function Test-AsksIfClosed {
    <#
      "Is school closed tomorrow?" is the same question the other way up, and
      "Yes - schools are open" is read as a yes by somebody in a hurry.
    #>
    param([string] $Norm)
    if ($Norm -match '\boff\b(?!\s*(?:campus|limits|the|my|his|her|their)\b)' -and
        $Norm -notmatch '\b(?:drop\w*|pay|show|turn\w*|cut|call|sign|take|kick) off\b|\bopen\b|\b(?:there|have|be) (?:any )?school\b') { return $true }
    return ($Norm -match '\b(closed|closing|close|cancel\w*|closings?|closures?|called off|out (today|tomorrow|this|next|on|for|mon|tue|wed|thu|fri)|(school|schools|classes|kids|students) (be )?out|snow day|day off|(mon|tues|wednes|thurs|fri)day off|school off|have off|off (today|tomorrow|from|on|for)|a holiday|no school)\b' -and
            ($Norm -match '\bno school\b' -or $Norm -notmatch '\bopen\b|\b(there|have|be) school\b'))
}

function Get-WeekAfter {
    <# "Next Wednesday", said on a Tuesday, may be tomorrow or the one after. #>
    param($Pack, $Ctx)
    $slot = $Ctx.Date
    if (-not $slot -or $slot.Kind -ne 'day' -or [string]$slot.Phrase -notmatch '^next \w+day$' -or ($slot.Start - $Ctx.Today.Date).TotalDays -gt 6) { return '' }
    $d = $slot.Start.AddDays(7); $head = "`nIf you mean $(Format-DateLong $d): "
    $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
    if ($dk.Kind -eq 'regular' -and -not $Ctx.School) {
        $some = Get-SomeSchools -Pack $Pack -Date $d -Ctx $Ctx
        if ($some.Info) { $dk = $some.Info } elseif ($some.Lines) { return $head + $some.Lines }
    }
    $why = if ($dk.Reason) { " ($($dk.Reason))" } else { '' }
    if ($dk.Kind -eq 'closed') { return "${head}schools are closed$why." }
    if ($dk.Kind -eq 'check') { return "${head}check with the district. $(Add-TerminalPeriod $dk.Reason)" }
    if ($dk.Kind -in @('early_dismissal', 'delayed_opening')) { return "$head$($dk.Kind -replace '_', ' ')$why." }
    if ($dk.Kind -eq 'regular' -and (Get-DayKind -Pack $Pack -Date $slot.Start -School $Ctx.School).Kind -ne 'regular') { return "${head}a normal full day." }
    return ''
}

function Get-TomorrowToo {
    <# What has been announced for tomorrow, for a question that named no day. #>
    param($Pack, $Ctx)
    if ($Ctx.Date) { return Get-WeekAfter $Pack $Ctx }
    $next = $Ctx.Today.Date.AddDays(1)
    $then = Get-DayKind -Pack $Pack -Date $next -School $Ctx.School
    if (-not $then.Alert -or $then.Kind -eq 'regular') { return '' }
    return "`n$(Format-DateLong $next) is different. $(Add-TerminalPeriod $then.Reason)"
}

function Invoke-Resolver-SchoolStatus {
    param($Pack, $Rules, $Ctx)
    # Without a published schedule every weekday looks like a normal school
    # day, so this would answer "yes, open" on Thanksgiving.
    if (-not (Test-PublishesSchoolSchedule -Pack $Pack) -and -not (Test-Announced $Pack $Ctx)) {
        return New-NoScheduleAnswer -Pack $Pack -Intent 'school_status'
    }
    $slot = $Ctx.Date
    if (-not $slot) {
        $year = Get-NamedYear $Ctx.Norm $Ctx.Today
        if ((Test-AsksAboutSomeOtherDay -Norm $Ctx.Norm -Rules $Rules) -or ($year -and $year -ne $Ctx.Today.Year)) {
            return New-Answer -Text ("I'm not sure which day you mean. Try naming the date - " +
                                     '"is there school on December 24" - or ask about today or tomorrow.') `
                              -Intent 'school_status' -Kind 'unclear_date' -Confidence 0.2 `
                              -Sources @((Get-DistrictInfo $Pack).Calendar)
        }
        $slot = New-DateSlot $Ctx.Today $Ctx.Today 'day' 'today'
    }

    $school = $Ctx.School
    $label  = if ($school) { [string](D $school 'name') } else { (Get-DistrictInfo $Pack).AllSchools }
    $isAre  = if ($school) { 'is' } else { 'are' }

    if ($slot.Kind -eq 'range') {
        $lines = @()
        $d = $slot.Start
        while ($d -le $slot.End) {
            $dk = Get-DayKind -Pack $Pack -Date $d -School $school
            $some = $null
            if ($dk.Kind -eq 'regular') {
                $some = Get-SomeSchools -Pack $Pack -Date $d -Ctx $Ctx
                if ($some.Info) { $dk = $some.Info }
            }
            if ($dk.Kind -ne 'weekend') {
                $desc = switch ($dk.Kind) {
                    'closed'          { "closed - $($dk.Reason)" }
                    'early_dismissal' { "early dismissal - $($dk.Reason)" }
                    'delayed_opening' { "delayed opening - $($dk.Reason)" }
                    'check'           { "check the $(if ($dk.Alert) { 'announcement' } else { 'calendar' }) - $($dk.Reason)" }
                    'regular'         { if ($some -and $some.Lines) { "not every school is the same. $($some.Lines)" } else { 'normal full day' } }
                    default           { 'no calendar entry' }
                }
                $lines += ('{0}: {1}' -f (Format-DateShort $d), $desc)
            }
            $d = $d.AddDays(1)
        }
        if (-not $lines.Count) {
            return New-Answer -Text ('There is no school {0}.' -f $(if ($slot.Phrase -match 'weekend') { $slot.Phrase } else { 'on a weekend' })) `
                              -Intent 'school_status' -Kind 'weekend' -Sources @((Get-DistrictInfo $Pack).Calendar) -Confidence 0.95
        }
        $txt = ("{0} for {1}:`n{2}" -f $label, $slot.Phrase, ($lines -join "`n"))
        return New-Answer -Text $txt -Intent 'school_status' -Kind 'range' `
                          -Sources @((Get-DistrictInfo $Pack).Events) -SchoolId $(if($school){[string](D $school 'id')}else{''})
    }

    $date = $slot.Start
    $dk = Get-DayKind -Pack $Pack -Date $date -School $school
    $some = $null
    if ($dk.Kind -eq 'regular') {
        $some = Get-SomeSchools -Pack $Pack -Date $date -Ctx $Ctx
        if ($some.Info) { $dk = $some.Info }
    }
    $src = @()
    if ($dk.Entry) { $src += [string](D $dk.Entry 'url') }
    if ($dk.Alert) { $src += (Get-DistrictInfo $Pack).Feed }
    $src += (Get-DistrictInfo $Pack).Calendar

    if ($dk.Kind -eq 'check') {
        return New-CheckAnswer -DayKind $dk -Date $date -Pack $Pack -School $school -Intent 'school_status' -Sources $src
    }

    # An announcement is worth marking as one - a parent should be able to see
    # that this came from the district saying so today, not from the calendar.
    $alertNote = ''
    if ($dk.Alert) {
        [datetime] $ap = [datetime]::MinValue
        if ([datetime]::TryParse([string](D $dk.Alert 'postedAt'), [ref]$ap)) {
            $alertNote = "`nDistrict announcement posted {0}." -f $ap.ToString('ddd MMM d, h:mm tt', [cultureinfo]::GetCultureInfo('en-US'))
        } else {
            $alertNote = "`nFrom a district announcement."
        }
    }

    $alertNote += Get-TomorrowToo $Pack $Ctx
    $yes = if (Test-AsksIfClosed $ctx.Norm) { 'No' } else { 'Yes' }
    $no = if ($yes -eq 'Yes') { 'No' } else { 'Yes' }
    # "Is tomorrow a full day", of a half day.
    $short = if ($ctx.Norm -match '\b(?:full|normal|regular)\s+(?:(?:school|class)\s+)?(?:day|schedule|hours)\b') { 'No' } else { $yes }
    switch ($dk.Kind) {
        'weekend' {
            $t = ('{0} is a {1}, so there is no school.' -f (Format-DateLong $date), $date.DayOfWeek) + $alertNote
            return New-Answer -Text $t -Intent 'school_status' -Kind 'weekend' -Sources $src -Confidence 0.95
        }
        'closed' {
            $t = $no + ' - {0} {1} closed on {2}.' -f $label, $isAre, (Format-DateLong $date)
            if ($dk.Reason) { $t += ' Reason: ' + (Add-TerminalPeriod $dk.Reason) }
            # Days kept back in case a snow day has to be made up.
            if ($dk.Entry -and $dk.Reason -match '\bmake[- ]?up\b') {
                $t += ' The district may hold school that day to make up for an emergency closing, so check closer to it.'
            }
            $t += $alertNote
            return New-Answer -Text $t -Intent 'school_status' -Kind 'closed' -Sources $src -Confidence 0.95
        }
        'early_dismissal' {
            $t = $short + ' - {0} {1} open on {2}, but it is an early dismissal day ({3}).' -f `
                 $label, $isAre, (Format-DateLong $date), $dk.Reason
            $t += "`n" + (Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind 'early_dismissal' -Info $dk)
            $t += $alertNote
            return New-Answer -Text $t -Intent 'school_status' -Kind 'early_dismissal' -Sources $src -Confidence 0.9
        }
        'delayed_opening' {
            $t = $short + ' - {0} {1} open on {2}, on a delayed opening ({3}).' -f `
                 $label, $isAre, (Format-DateLong $date), $dk.Reason
            $t += "`n" + (Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind 'delayed_opening' -Info $dk)
            $t += $alertNote
            return New-Answer -Text $t -Intent 'school_status' -Kind 'delayed_opening' -Sources $src -Confidence 0.9
        }
        'regular' {
            $t = $yes + ' - {0} {1} open on {2}, a normal full day.' -f $label, $isAre, (Format-DateLong $date)
            if ($some) { $t += $some.Note }
            $t += $alertNote
            return New-Answer -Text $t -Intent 'school_status' -Kind 'open' -Sources $src -Confidence 0.85
        }
        default {
            return New-UnknownDayAnswer -DayKind $dk -Date $date -Intent 'school_status' -Sources $src
        }
    }
}

$script:NumberWords = @{ a = 1; an = 1; one = 1; two = 2; three = 3; four = 4; half = 0.5; fifteen = 15; thirty = 30; forty = 40; sixty = 60; ninety = 90 }
$script:LengthRe = '\b(\d{1,3}(?:\.\d)?|one|two|three|four|fifteen|thirty|forty|sixty|ninety|half(?:[\s-]+an)?|an?)([\s-]+and[\s-]+a[\s-]+half)?[\s-]*(?:\(\d{1,3}\)[\s-]*)?(hours?|hrs?|minutes?|mins?)\b\.?(\s+and\s+a\s+half)?(?:,?\s+(?:and\s+)?(\d{1,2}|fifteen|thirty|forty)[\s-]*(?:minutes?|mins?)\b)?'

function Get-DelayMinutes {
    <#
      How long a delay is, in minutes, from what the district wrote. 0 when it
      does not say, and -1 when it gives more than one length.
    #>
    param([string] $Text, [switch] $Early)
    $half = [string][char]0x00BD
    $t = $Text.ToLowerInvariant()
    $t = [regex]::Replace($t, "(\d)[\s-]*(?:$half|[\s-]1\s*/\s*2(?!\d))", '$1.5')
    $t = [regex]::Replace($t, "$half|(^|[^\d.])1\s*/\s*2(?!\d)", '$1 0.5 ')
    $num = { param($W) if ($script:NumberWords.ContainsKey($W)) { [double]$script:NumberWords[$W] } else { [double]::Parse($W, [cultureinfo]::InvariantCulture) } }
    $delay = @(); $late = @()
    foreach ($m in [regex]::Matches($t, $script:LengthRe)) {
        # The nearest of the words that make it the length of a delay, and not
        # of something else. A delay counts for more than something "late",
        # which may be the buses.
        $end = $m.Index + $m.Length; $from = [math]::Max(0, $m.Index - 25)
        $after = ($t.Substring($end, [math]::Min(30, $t.Length - $end)) -split '[.;!\n]')[0]
        $before = @($t.Substring($from, $m.Index - $from) -split '[.;,!\n]')[-1]
        $w = [regex]::Match($after, $(if ($Early) { '\b(early|earlier|before)' } else { '\b(delay|late)' }))
        if (-not $w.Success -and -not $Early) { $w = [regex]::Match($before, '.*\b(delay|late)') }
        if (-not $w.Success) { continue }
        $n = & $num ($m.Groups[1].Value -split '[\s-]')[0]
        if ($m.Groups[2].Success -or $m.Groups[4].Success) { $n += 0.5 }
        if ($m.Groups[3].Value[0] -eq 'h') { $n *= 60 }
        if ($m.Groups[5].Success) { $n += & $num $m.Groups[5].Value }
        $n = [int][math]::Floor($n + 0.5)
        if (-not $n) { continue }
        if ($Early -or $w.Groups[1].Value -eq 'delay') { if ($delay -notcontains $n) { $delay += $n } }
        elseif ($late -notcontains $n) { $late += $n }
    }
    $all = @(if ($delay.Count) { $delay } else { $late })
    if ($all.Count -gt 1) { return -1 }
    if ($all.Count) { return $all[0] }
    return 0
}

function Get-DelayWords {
    <# "two-hour", "90-minute". #>
    param([int] $Minutes)
    switch ($Minutes) { 60 { 'one-hour' } 120 { 'two-hour' } 180 { 'three-hour' } default { "$Minutes-minute" } }
}

function Get-PublishedDelay {
    <# How late the published delayed times start, in minutes. #>
    param($Pack)
    $at = { param($T) if ([string]$T -match '^(\d{1,2}):(\d{2})$') { [int]$Matches[1] * 60 + [int]$Matches[2] } else { 0 } }
    foreach ($b in (DA $Pack 'bells')) {
        $late = & $at (D (D $b 'delayed') 'start'); $usual = & $at (D (D $b 'regular') 'start')
        if ($late -and $usual -and $late -gt $usual) { return $late - $usual }
    }
    return 0
}

function Test-OtherTimes {
    <#
      Whether an announcement names a time of day that the published hours for
      such a day do not. "All schools dismiss at 1:00", where the high schools
      would on such a day and the elementary schools an hour later, is another
      time for the elementary schools.
    #>
    param($Pack, [string] $Text, [string] $Kind, [string] $Level)
    $field = if ($Kind -eq 'delayed_opening') { 'delayed' } else { 'early' }
    $edge = if ($Kind -eq 'delayed_opening') { 'start' } else { 'end' }
    $known = @{}; $mine = @{}; $said = @{}
    foreach ($b in (DA $Pack 'bells')) {
        $span = D $b $field
        if (-not $span) { continue }
        foreach ($at in @('start', 'end')) {
            if ([string](D $span $at) -notmatch '^(\d{1,2}):(\d{2})$') { continue }
            $clock = '{0}:{1}' -f ((([int]$Matches[1] + 11) % 12) + 1), $Matches[2]
            $known[$clock] = $true
            if ($at -eq $edge -and (-not $Level -or [string](D $b 'level') -eq $Level)) { $mine[$clock] = $true }
        }
    }
    if (-not $known.Count) { return $false }
    foreach ($m in [regex]::Matches($Text, '(?i)\b(1[0-2]|0?[1-9])(?::([0-5]\d))?\s*(?:a\.?m\b|p\.?m\b)|\b(1[0-2]|0?[1-9]):([0-5]\d)\b|\bat (1[0-2]|[1-9])\b(?![:/\d]| *-? *(?:schools|hours?|percent|of\b))|\bnoon\b')) {
        # "Posted at 5:30 AM", "we will update you by 6 a.m."
        $from = [math]::Max(0, $m.Index - 24)
        if ($Text.Substring($from, $m.Index - $from) -match '\b(posted|updated?|as of|by|before|doors|breakfast|lunch|care|sent|until)\b[^.;,]{0,12}$') { continue }
        $h = if ($m.Groups[1].Success) { $m.Groups[1].Value } elseif ($m.Groups[3].Success) { $m.Groups[3].Value } elseif ($m.Groups[5].Success) { $m.Groups[5].Value } else { '12' }
        $mm = if ($m.Groups[2].Success) { $m.Groups[2].Value } elseif ($m.Groups[4].Success) { $m.Groups[4].Value } else { '00' }
        $said[('{0}:{1}' -f [int]$h, $mm)] = $true
    }
    if (@($said.Keys | Where-Object { -not $known.ContainsKey($_) }).Count) { return $true }
    return ($said.Count -gt 0 -and @($mine.Keys | Where-Object { -not $said.ContainsKey($_) }).Count -gt 0)
}

function Get-OtherDelay {
    <#
      '' when the published delayed times fit this delay. Otherwise what to
      say in their place: they are for one length of delay, and a 90-minute
      one does not start when they say.
    #>
    param($Pack, $Info, [string] $Level = '')
    if (-not $Info -or $Info.Kind -notin @('delayed_opening', 'early_dismissal')) { return '' }
    if ($Info.Also) { return 'The published times are for a delayed opening or an early dismissal, not for both on one day, so check with the district.' }
    $text = [string]$Info.Reason
    if ($Info.Alert) {
        $text = [string](D $Info.Alert 'full'); if (-not $text) { $text = [string](D $Info.Alert 'text') }
        if (Test-OtherTimes $Pack $text $Info.Kind $Level) { return 'The announcement gives times of its own, so go by those.' }
    }
    if ($Info.Kind -eq 'early_dismissal') {
        # "Dismissing one hour early", where the published times are two.
        $by = Get-DelayMinutes $text -Early
        if (-not $by) { return '' }
        $at = { param($T) [int]$T.Substring(0, 2) * 60 + [int]$T.Substring(3, 2) }
        foreach ($b in (DA $Pack 'bells')) {
            $early = [string](D (D $b 'early') 'end'); $full = [string](D (D $b 'regular') 'end')
            if ($early -and $full -and (& $at $full) - (& $at $early) -ne $by) {
                return 'The published times are for the usual early dismissal, so I don''t have the times for this one.'
            }
        }
        return ''
    }
    $said = Get-DelayMinutes $text
    $usual = Get-PublishedDelay $Pack
    if (-not $said -or -not $usual -or $said -eq $usual) { return '' }
    if ($said -lt 0) { return 'The announcement gives more than one length of delay, so check it for the times.' }
    return "The published times are for a $(Get-DelayWords $usual) delay, so I don't have the times for this one."
}

function Get-BellLines {
    param($Pack, $Ctx, [string] $DayKind, $Info = $null)
    $other = Get-OtherDelay $Pack $Info $(if ($Ctx.Level) { $Ctx.Level } elseif ($Ctx.School) { [string](D $Ctx.School 'level') } else { '' })
    if ($other) { return $other }
    $lvls = @()
    if ((D $Ctx 'Levels')) { $lvls = @(D $Ctx 'Levels') }
    elseif ($Ctx.Level)  { $lvls = @($Ctx.Level) }
    elseif ($Ctx.School) { $lvls = @([string](D $Ctx.School 'level')) }
    else                 { $lvls = @('elementary', 'middle', 'high') }

    $field = switch ($DayKind) {
        'early_dismissal' { 'early' }
        'delayed_opening' { 'delayed' }
        default           { 'regular' }
    }

    $lines = @()
    foreach ($lvl in $lvls) {
        foreach ($b in (Get-BellsForLevel -Pack $Pack -Level $lvl)) {
            $sch = D $b $field
            if (-not $sch) { continue }
            $s = Format-Time12 ([string](D $sch 'start'))
            $e = Format-Time12 ([string](D $sch 'end'))
            if (-not $s) { continue }
            $lines += ('{0}: {1} to {2}' -f (Get-LevelLabel $lvl (Get-DistrictInfo $Pack).LevelLabels), $s, $e)
        }
    }
    return ($lines | Select-Object -Unique) -join "`n"
}

function Invoke-Resolver-DaySchedule {
    param($Pack, $Rules, $Ctx)
    if (-not (Test-PublishesSchoolSchedule -Pack $Pack) -and -not (Test-Announced $Pack $Ctx)) {
        return New-NoScheduleAnswer -Pack $Pack -Intent 'day_schedule'
    }
    $asked = $Ctx.ScheduleKind
    $slot  = $Ctx.Date
    if (-not $slot) { $slot = New-DateSlot $Ctx.Today $Ctx.Today 'day' 'today' }

    # "is there an early dismissal this week" - scan the range.
    if ($slot.Kind -eq 'range') {
        $hits = @()
        $d = $slot.Start
        while ($d -le $slot.End) {
            $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
            $some = $null
            if ($dk.Kind -eq 'regular') {
                $some = Get-SomeSchools -Pack $Pack -Date $d -Ctx $Ctx
                if ($some.Info) { $dk = $some.Info }
            }
            $word = if ($asked -eq 'single_session') { 'early dismissal' } else { ([string]$asked) -replace '_', ' ' }
            if ($some -and $some.Lines -and (-not $asked -or $some.Lines.ToLowerInvariant().Contains($word))) {
                $hits += [pscustomobject]@{ D = $d; R = "some schools only. $($some.Lines)" }
            }
            elseif ($asked -and $dk.Kind -eq $asked) { $hits += [pscustomobject]@{ D = $d; R = $dk.Reason } }
            elseif ($dk.Kind -eq 'check') { $hits += [pscustomobject]@{ D = $d; R = "check the calendar: $($dk.Reason)" } }
            elseif (-not $asked -and $dk.Kind -in @('early_dismissal','delayed_opening','closed')) {
                $hits += [pscustomobject]@{ D = $d; R = "$($dk.Kind): $($dk.Reason)" }
            }
            $d = $d.AddDays(1)
        }
        if (-not $hits.Count) {
            $what = if ($asked) { ($asked -replace '_', ' ') } else { 'schedule change' }
            return New-Answer -Text ("No {0} is listed for {1}." -f $what, $slot.Phrase) `
                              -Intent 'day_schedule' -Kind 'none' -Confidence 0.85 `
                              -Sources @((Get-DistrictInfo $Pack).Events)
        }
        $lines = foreach ($h in $hits) { '{0} - {1}' -f (Format-DateShort $h.D), $h.R }
        return New-Answer -Text (("For {0}:`n" -f $slot.Phrase) + ($lines -join "`n")) `
                          -Intent 'day_schedule' -Kind 'range' -Confidence 0.9 `
                          -Sources @((Get-DistrictInfo $Pack).Events)
    }

    $date = $slot.Start
    $dk = Get-DayKind -Pack $Pack -Date $date -School $Ctx.School
    $some = $null
    if ($dk.Kind -eq 'regular') {
        $some = Get-SomeSchools -Pack $Pack -Date $date -Ctx $Ctx
        if ($some.Info) { $dk = $some.Info }
    }
    if ($dk.Kind -eq 'unknown') {
        return New-UnknownDayAnswer -DayKind $dk -Date $date -Intent 'day_schedule' -Sources @((Get-DistrictInfo $Pack).Calendar)
    }
    $src = @()
    if ($dk.Entry) { $src += [string](D $dk.Entry 'url') }
    $src += (Get-DistrictInfo $Pack).Hours

    if ($dk.Kind -eq 'weekend') {
        return New-Answer -Text ('{0} is a {1} - no school.' -f (Format-DateLong $date), $date.DayOfWeek) `
                          -Intent 'day_schedule' -Kind 'weekend' -Sources $src -Confidence 0.95
    }
    if ($dk.Kind -eq 'closed') {
        $t = 'Schools are closed on {0}{1}, so there is no dismissal.' -f (Format-DateLong $date), `
             $(if ($dk.Reason) { " ($($dk.Reason))" } else { '' })
        return New-Answer -Text $t -Intent 'day_schedule' -Kind 'closed' -Sources $src -Confidence 0.92
    }
    if ($dk.Kind -eq 'check') {
        return New-CheckAnswer -DayKind $dk -Date $date -Pack $Pack -School $Ctx.School -Intent 'day_schedule' -Sources $src
    }

    $effective = $asked
    if (-not $effective) { $effective = 'early_dismissal' }
    # The district runs "Single Session Day" and "Early Dismissal" on the same
    # shortened bell schedule, and Get-DayKind folds both into
    # early_dismissal. Fold the question the same way, or asking about a
    # single session day on a single session day answers "no". The calendar's
    # own title is echoed back, so the reply still names which one it is.
    if ($effective -eq 'single_session') { $effective = 'early_dismissal' }

    if ($dk.Kind -eq $effective -or $dk.Also -eq $effective) {
        $what = $effective -replace '_', ' '
        $t = 'Yes - {0} is {1} {2} ({3}).' -f (Format-DateLong $date), `
             $(if ($what -match '^[aeiou]') { 'an' } else { 'a' }), $what, $dk.Reason
        $bl = Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind $effective -Info $dk
        if ($bl) { $t += "`n" + $bl }
        return New-Answer -Text ($t + (Get-TomorrowToo $Pack $Ctx)) -Intent 'day_schedule' -Kind $effective -Sources $src -Confidence 0.92
    }

    $what = $effective -replace '_', ' '
    $t = 'No - {0} is not {1} {2}.' -f (Format-DateLong $date), `
         $(if ($what -match '^[aeiou]') { 'an' } else { 'a' }), $what
    if ($some -and $some.Note) {
        if ($some.Lines.ToLowerInvariant().Contains($what)) {
            $t = '{0} is {1} {2} at some schools only. {3}' -f (Format-DateLong $date), `
                 $(if ($what -match '^[aeiou]') { 'an' } else { 'a' }), $what, $some.Lines
        } else { $t += $some.Note }
    } elseif ($dk.Kind -eq 'regular') {
        $t += ' It is a normal full day.'
        $bl = Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind 'regular'
        if ($bl) { $t += "`n" + $bl }
    } elseif ($dk.Kind -in @('early_dismissal','delayed_opening')) {
        $t += (' It is listed as {0} ({1}).' -f ($dk.Kind -replace '_',' '), $dk.Reason)
    }
    return New-Answer -Text ($t + (Get-TomorrowToo $Pack $Ctx)) -Intent 'day_schedule' -Kind 'no' -Sources $src -Confidence 0.88
}

function Invoke-Resolver-BellTimes {
    param($Pack, $Rules, $Ctx)
    $slot = $Ctx.Date
    $date = if ($slot -and $slot.Kind -eq 'day') { $slot.Start } else { $null }
    $soon = ''; $usual = $false
    # "What time does school end on the last day"
    $edge = [regex]::Match($Ctx.Norm, '\b(first|last) day\b(?! of (?:the )?(?:week|month))')
    # "What time does school start", on the morning of a delay.
    if (-not $slot -and -not $edge.Success -and (-not $Ctx.ScheduleKind -or $Ctx.ScheduleKind -eq 'closed')) {
        $now = Get-DayKind -Pack $Pack -Date $Ctx.Today.Date -School $Ctx.School
        $next = $Ctx.Today.Date.AddDays(1)
        if (($now.Alert -or $now.Entry) -and $now.Kind -ne 'regular') {
            if ($now.Alert -or $now.Kind -in @('early_dismissal', 'delayed_opening')) { $date = $Ctx.Today.Date; $usual = -not $now.Alert }
            else { $soon = "`nToday, $(Format-DateLong $Ctx.Today.Date), is not a regular day. $(Add-TerminalPeriod $now.Reason)" }
        } else {
            $then = Get-DayKind -Pack $Pack -Date $next -School $Ctx.School
            if (($then.Alert -or $then.Entry) -and $then.Kind -ne 'regular') { $soon = "`n$(Format-DateLong $next) is different. $(Add-TerminalPeriod $then.Reason)" }
        }
    }

    $dayKind = 'regular'; $reason = ''; $note = ''; $day = $null

    if (-not $date -and -not $slot -and $edge.Success) {
        $info = Get-ScheduleInfo -Pack $Pack; $now = $Ctx.Today.ToString('yyyy-MM-dd'); $which = $edge.Groups[1].Value
        $e = @(DA $Pack 'calendar' | Where-Object {
            $en = [string](D $_ 'endDate'); if (-not $en) { $en = [string](D $_ 'date') }
            (Get-YearEdge $_) -eq $which -and (Test-SpeaksFor $_ $Ctx.School $info) -and ($which -eq 'first' -or [string]::CompareOrdinal($en, $now) -ge 0) } |
            Sort-Stable { [string](D $_ 'date') })
        if ($e.Count) {
            $e = $e[-1]; $en = [string](D $e 'endDate')
            $date = Parse-PackDate $(if ($which -eq 'last' -and $en -and [string](D $e 'title') -notmatch '\bsummer\b') { $en } else { [string](D $e 'date') })
            $soon = ''
        }
    }

    # "what time does school start on a delayed opening" names the day type
    # instead of a date - answer for that schedule, not the regular one.
    if (-not $date -and $Ctx.ScheduleKind) {
        switch ($Ctx.ScheduleKind) {
            'delayed_opening' { $dayKind = 'delayed_opening'; $day = New-DayKind 'delayed_opening' $Ctx.Norm $null }
            'early_dismissal' { $dayKind = 'early_dismissal' }
            'single_session'  { $dayKind = 'early_dismissal' }
        }
    }

    if ($date) {
        $dk = Get-DayKind -Pack $Pack -Date $date -School $Ctx.School
        if ($dk.Kind -eq 'regular') {
            $some = Get-SomeSchools -Pack $Pack -Date $date -Ctx $Ctx
            if ($some.Info) { $dk = $some.Info }
            $note = $some.Note
        }
        if ($dk.Kind -eq 'unknown') {
            return New-UnknownDayAnswer -DayKind $dk -Date $date -Intent 'bell_times' -Sources @((Get-DistrictInfo $Pack).Calendar)
        }
        if ($dk.Kind -eq 'weekend') {
            return New-Answer -Text ('{0} is a {1} - no school.' -f (Format-DateLong $date), $date.DayOfWeek) `
                              -Intent 'bell_times' -Kind 'weekend' -Confidence 0.95 `
                              -Sources @((Get-DistrictInfo $Pack).Hours)
        }
        if ($dk.Kind -eq 'closed') {
            return New-Answer -Text ('Schools are closed on {0}{1}.' -f (Format-DateLong $date), `
                                     $(if ($dk.Reason) { " ($($dk.Reason))" } else { '' })) `
                              -Intent 'bell_times' -Kind 'closed' -Confidence 0.92 `
                              -Sources @((Get-DistrictInfo $Pack).Calendar)
        }
        if ($dk.Kind -eq 'check') {
            return New-CheckAnswer -DayKind $dk -Date $date -Pack $Pack -School $Ctx.School -Intent 'bell_times' `
                                   -Sources @((Get-DistrictInfo $Pack).Calendar)
        }
        if ($dk.Kind -in @('early_dismissal','delayed_opening')) { $dayKind = $dk.Kind; $reason = $dk.Reason; $day = $dk }
    }

    $bl = Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind $dayKind -Info $day
    if (-not $bl) {
        return New-Answer -Text "I don't have published hours for that." -Intent 'bell_times' -Kind 'none' -Confidence 0.3
    }

    $head = if ($date) {
        if ($dayKind -eq 'regular') { 'Hours for {0}:' -f (Format-DateLong $date) }
        else { '{0} is {1} ({2}). Hours:' -f (Format-DateLong $date), ($dayKind -replace '_',' '), $reason }
    } elseif ($dayKind -eq 'delayed_opening') {
        'Delayed opening hours:'
    } elseif ($dayKind -eq 'early_dismissal') {
        'Early dismissal / single session hours:'
    } else {
        'Regular school hours:'
    }
    # "What time is dismissal Thursday and Friday", "this week": the days that
    # are not like the others.
    $few = $slot -and $slot.Kind -ne 'day' -and $dayKind -eq 'regular' -and ($slot.End - $slot.Start).TotalDays -le 7
    if ($few) {
        $odd = @()
        for ($d = $slot.Start; $d -le $slot.End; $d = $d.AddDays(1)) {
            $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
            if ($dk.Kind -eq 'regular' -and -not $Ctx.School) {
                $some = Get-SomeSchools -Pack $Pack -Date $d -Ctx $Ctx
                if ($some.Info) { $dk = $some.Info } elseif ($some.Lines) { $odd += "$(Format-DateLong $d): $($some.Lines)" }
            }
            if ($dk.Kind -eq 'unknown') { return New-UnknownDayAnswer -DayKind $dk -Date $d -Intent 'bell_times' -Sources @((Get-DistrictInfo $Pack).Calendar) }
            if ($dk.Kind -in @('weekend', 'regular')) { continue }
            $why = if ($dk.Reason) { " ($($dk.Reason))" } else { '' }
            $odd += if ($dk.Kind -eq 'closed') { "$(Format-DateLong $d): schools are closed$why." }
                elseif ($dk.Kind -eq 'check') { "$(Format-DateLong $d): check with the district. $(Add-TerminalPeriod $dk.Reason)" }
                else { "$(Format-DateLong $d) is $($dk.Kind -replace '_', ' ')${why}:`n$(Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind $dk.Kind -Info $dk)" }
        }
        if ($odd.Count) { $note += "`nNot every day is a regular day:`n" + ($odd -join "`n") }
    }

    $t = "$head`n$bl$note$soon"
    $t += Get-WeekAfter $Pack $Ctx
    if ($usual) { $t += "`nOn a regular day:`n$(Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind 'regular')" }
    if ($dayKind -eq 'regular' -and -not $date -and -not $few) {
        $t += "`nDelayed opening starts 2 hours later; early dismissal/single session ends early."
    }
    return New-Answer -Text $t -Intent 'bell_times' -Kind $dayKind -Confidence 0.9 `
                      -Sources @((Get-DistrictInfo $Pack).Hours) `
                      -SchoolId $(if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' })
}

function Get-NextOpenOrOff {
    <# "When is the next school day", "the next long weekend". #>
    param($Pack, $Ctx, [switch] $Weekend)
    if (-not (Test-PublishesSchoolSchedule -Pack $Pack)) { return New-NoScheduleAnswer -Pack $Pack -Intent 'next_occurrence' }
    $src = @((Get-DistrictInfo $Pack).Calendar); $unsure = @(); $unknown = $false
    for ($i = 1; $i -lt 200; $i++) {
        $d = $Ctx.Today.Date.AddDays($i)
        $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
        if ($dk.Kind -eq 'weekend') { continue }
        if ($Weekend) {
            if ($dk.Kind -ne 'closed' -or [int]$d.DayOfWeek -notin @(1, 5)) { continue }
            $off = { param($x) (Get-DayKind -Pack $Pack -Date $x -School $Ctx.School).Kind -in @('weekend', 'closed') }
            $a = $d; $z = $d
            while ((& $off $a.AddDays(-1)) -and ($d - $a).TotalDays -lt 14) { $a = $a.AddDays(-1) }
            while ((& $off $z.AddDays(1)) -and ($z - $d).TotalDays -lt 14) { $z = $z.AddDays(1) }
            return New-Answer -Text ('The next one is {0}. {1}' -f (Format-DateRange $a $z), (Add-TerminalPeriod $dk.Reason)) `
                              -Intent 'next_occurrence' -Kind 'closed' -Sources $src -Confidence 0.85
        }
        if ($dk.Kind -eq 'closed') { continue }
        if ($dk.Kind -eq 'check') { $unsure += "I can't tell about $(Format-DateLong $d): $(Add-TerminalPeriod $dk.Reason)"; continue }
        if ($dk.Kind -eq 'unknown') {
            if ($unsure.Count) { continue }
            $unsure += "I don't have a calendar entry for $(Format-DateLong $d) ($($dk.Reason))."
            if ($i -gt 14) { break }
            continue
        }
        $how = if ($dk.Kind -eq 'early_dismissal') { ", an early dismissal day ($($dk.Reason))" } elseif ($dk.Kind -eq 'delayed_opening') { ", on a delayed opening ($($dk.Reason))" } else { '' }
        $what = if ($unsure.Count) { 'day I can be sure of' } else { 'school day' }
        return New-Answer -Text (($unsure + "The next $what is $(Format-DateLong $d)$how.") -join "`n") -Intent 'next_occurrence' -Kind 'open' -Sources $src -Confidence 0.85
    }
    return New-Answer -Text (($unsure + 'Check the district calendar to be sure.') -join "`n") -Intent 'next_occurrence' -Kind 'none' -Sources $src -Confidence 0.4
}

function Invoke-Resolver-NextOccurrence {
    param($Pack, $Rules, $Ctx)
    if ($Ctx.Norm -match '\bnext (school day|day of (school|classes))\b|\bwhen is school next\b') { return Get-NextOpenOrOff $Pack $Ctx }
    if ($Ctx.Norm -match '\blong weekend\b') { return Get-NextOpenOrOff $Pack $Ctx -Weekend }
    $kind = $Ctx.ScheduleKind
    $wanted = switch ($kind) {
        'early_dismissal' { @('early_dismissal','single_session') }
        'single_session'  { @('single_session') }
        'delayed_opening' { @('delayed_opening') }
        'closed'          { @('closed','break','no_school_students') }
        default           { @('closed','break','no_school_students','early_dismissal','single_session','delayed_opening') }
    }

    $today = $Ctx.Today.Date
    $sid = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
    $best = $null; $bestDate = $null
    foreach ($e in (DA $Pack 'calendar')) {
        if (([string](D $e 'kind')) -notin $wanted) { continue }
        $scope = [string](D $e 'scope')
        if ($scope -ne 'district') {
            if (-not $sid) { continue }
            if ((DA $e 'schoolIds') -notcontains $sid) { continue }
        }
        $s = Parse-PackDate ([string](D $e 'date'))
        if (-not $s -or $s -lt $today) { continue }
        if ($bestDate -and $s -ge $bestDate) { continue }
        # Closed for snow, or called off, since the calendar was printed.
        if ($scope -eq 'district' -and [string](D $e 'endDate') -in @('', [string](D $e 'date'))) {
            $now = Get-DayKind -Pack $Pack -Date $s -School $Ctx.School
            if ($now.Alert -and $now.Kind -ne 'check' -and $wanted -notcontains $now.Kind) { continue }
        }
        $bestDate = $s; $best = $e
    }

    # Announced, and so not on the calendar.
    $kinds = switch ($kind) { 'closed' { @('closed') } 'delayed_opening' { @('delayed_opening') }
        { $_ -in @('early_dismissal', 'single_session') } { @('early_dismissal') } default { @('closed', 'delayed_opening', 'early_dismissal') } }
    $told = @(DA $Pack 'alerts' | ForEach-Object { [string](D $_ 'date') } | Sort-Object -Unique)
    foreach ($day in $told) {
        $d = Parse-PackDate $day
        if (-not $d -or $d -lt $today -or ($bestDate -and $bestDate -le $d)) { continue }
        $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
        if (-not $dk.Alert -or $dk.Kind -notin $kinds) { continue }
        $n = [int]($d - $today).TotalDays
        $t = 'The next one is {0} ({1}), from an announcement: {2}' -f (Format-DateLong $d), $(switch ($n) { 0 { 'today' } 1 { 'tomorrow' } default { "in $n days" } }), (Add-TerminalPeriod $dk.Reason)
        $bl = if ($dk.Kind -eq 'closed') { '' } else { Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind $dk.Kind -Info $dk }
        if ($bl) { $t += "`n" + $bl }
        return New-Answer -Text $t -Intent 'next_occurrence' -Kind $dk.Kind -Confidence 0.9 -Sources @((Get-DistrictInfo $Pack).Feed)
    }

    # "Veterans Day", with no word on whether school is closed for it.
    $maybeOff = ''
    if (-not $kind -or $kind -eq 'closed') {
        $first = $null; $key = $today.ToString('yyyy-MM-dd')
        foreach ($e in (DA $Pack 'calendar')) {
            $day = [string](D $e 'date')
            if ([string](D $e 'kind') -ne 'check' -or [string]::CompareOrdinal($day, $key) -lt 0) { continue }
            if ([string](D $e 'scope') -ne 'district' -and (-not $sid -or (DA $e 'schoolIds') -notcontains $sid)) { continue }
            if (($best -and [string]::CompareOrdinal($day, [string](D $best 'date')) -ge 0) -or ($first -and [string]::CompareOrdinal($day, [string](D $first 'date')) -ge 0)) { continue }
            if ((Get-DayKind -Pack $Pack -Date (Parse-PackDate $day) -School $Ctx.School).Kind -eq 'check') { $first = $e }
        }
        if ($first) { $maybeOff = "`nBefore that, the calendar lists `"{0}`" on {1} without saying whether school is closed, so check with the district." -f [string](D $first 'title'), (Format-DateLong (Parse-PackDate ([string](D $first 'date')))) }
    }

    # At some schools, when none is chosen, and sooner than the district's.
    $sooner = ''; $early = $null
    if (-not $sid) {
        $cal = @(DA $Pack 'calendar')
        $schools = @(DA $Pack 'schools' | Where-Object { -not $Ctx.Level -or [string](D $_ 'level') -eq $Ctx.Level })
        foreach ($e in $cal) {
            $day = [string](D $e 'date')
            if ([string](D $e 'kind') -notin $wanted -or [string](D $e 'scope') -eq 'district' -or [string]::CompareOrdinal($day, $today.ToString('yyyy-MM-dd')) -lt 0) { continue }
            if ($best -and [string]::CompareOrdinal($day, [string](D $best 'date')) -ge 0) { continue }
            if ($early -and [string]::CompareOrdinal($day, [string](D $early 'date')) -ge 0) { continue }
            if (-not @($schools | Where-Object { @(DA $e 'schoolIds') -contains [string](D $_ 'id') }).Count) { continue }
            $over = @($cal | Where-Object {
                $en = [string](D $_ 'endDate'); if (-not $en) { $en = [string](D $_ 'date') }
                [string](D $_ 'scope') -eq 'district' -and $script:OffKinds -contains [string](D $_ 'kind') -and
                [string]::CompareOrdinal([string](D $_ 'date'), $day) -le 0 -and [string]::CompareOrdinal($en, $day) -ge 0 })
            if (-not $over.Count) { $early = $e }
        }
    }
    if ($early) {
        $day = [string](D $early 'date')
        $on = @(foreach ($s in $schools) {
            $id = [string](D $s 'id')
            if (@($cal | Where-Object { [string](D $_ 'date') -eq $day -and [string](D $_ 'kind') -in $wanted -and @(DA $_ 'schoolIds') -contains $id }).Count) {
                $n = [string](D $s 'shortName'); if ($n) { $n } else { [string](D $s 'name') }
            }
        })
        $s = Parse-PackDate $day; $e2 = Parse-PackDate ([string](D $early 'endDate')); if (-not $e2) { $e2 = $s }
        $sooner = '{0}: {1} - {2} ({3}).' -f $(if ($best) { "`nSooner, at some schools only" } else { 'The next one is at some schools only' }),
            (Format-DateRange $s $e2), [string](D $early 'title'), (Join-Names $on)
        if (-not $best) {
            return New-Answer -Text $sooner -Intent 'next_occurrence' -Kind ([string](D $early 'kind')) -Confidence 0.8 -Sources @([string](D $early 'url'))
        }
    }

    if (-not $best -and $maybeOff) {
        return New-Answer -Text ('The' + $maybeOff.Substring("`nBefore that, the".Length)) -Intent 'next_occurrence' -Kind 'check' -Confidence 0.6 -Sources @((Get-DistrictInfo $Pack).Calendar)
    }
    if (-not $best) {
        $what = if ($kind) { ($kind -replace '_',' ') } else { 'schedule change' }
        return New-Answer -Text ("Nothing further is published for a {0} this school year." -f $what) `
                          -Intent 'next_occurrence' -Kind 'none' -Confidence 0.6 `
                          -Sources @((Get-DistrictInfo $Pack).Events)
    }

    $s  = Parse-PackDate ([string](D $best 'date'))
    $e2 = Parse-PackDate ([string](D $best 'endDate')); if (-not $e2) { $e2 = $s }
    $days = [int]($s - $today).TotalDays
    $when = switch ($days) { 0 { 'today' } 1 { 'tomorrow' } default { "in $days days" } }
    $change = Get-DayKind -Pack $Pack -Date $s -School $Ctx.School
    if ($change.Kind -eq 'check' -and $change.Alert) {
        return New-Answer -Text (('The calendar lists {0} on {1} ({2}), but an announcement may change that: "{3}" Check with the district to be sure.' -f [string](D $best 'title'), (Format-DateLong $s), $when, $change.Reason) + $sooner) `
                          -Intent 'next_occurrence' -Kind 'check' -Confidence 0.6 -Sources @((Get-DistrictInfo $Pack).Feed, [string](D $best 'url'))
    }
    $t = 'The next one is {0} - {1} ({2}).' -f (Format-DateRange $s $e2), [string](D $best 'title'), $when
    $t += $maybeOff
    $bk = [string](D $best 'kind')
    if ($bk -in @('early_dismissal','single_session','delayed_opening')) {
        $bl = Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind $(if ($bk -eq 'delayed_opening') { 'delayed_opening' } else { 'early_dismissal' })
        if ($bl) { $t += "`n" + $bl }
    }
    return New-Answer -Text ($t + $sooner) -Intent 'next_occurrence' -Kind $bk -Confidence 0.9 `
                      -Sources @([string](D $best 'url'))
}

function Test-InYear {
    <# Whether an entry starts in the calendar year, or else the school year, that was named. #>
    param([string] $Day, [int] $Year, [int] $SchoolYear)
    if ($Year) { return $Day.StartsWith("$Year") }
    return ([string]::CompareOrdinal($Day, "$SchoolYear-07-01") -ge 0 -and [string]::CompareOrdinal($Day, "$($SchoolYear + 1)-07-01") -lt 0)
}

function Get-LastBefore {
    <# "When is the last day of school before winter break?" Null when the calendar has no such break. #>
    param($Pack, $Rules, $Ctx)
    $m = [regex]::Match($Ctx.Norm, '\blast (?:school |full )?day\b.*?\b(?:before|until) (?:the )?(.+)$')
    if (-not $m.Success) { return $null }
    $edge = Get-BreakEdge -Rest $m.Groups[1].Value -Before $true -Today $Ctx.Today -Rules $Rules -Pack $Pack -School $Ctx.School
    if (-not $edge) {
        $slot = Resolve-DateSlot -Norm $m.Groups[1].Value -Today $Ctx.Today -Rules $Rules -Pack $Pack -School $Ctx.School
        if (-not $slot -or $slot.Kind -ne 'day') { return $null }
        $edge = $slot.Start
    }
    $src = @((Get-DistrictInfo $Pack).Calendar)
    for ($i = 1; $i -le 12; $i++) {
        $d = $edge.AddDays(-$i); $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
        if ($dk.Kind -in @('weekend', 'closed')) { continue }
        if ($dk.Kind -notin @('regular', 'early_dismissal', 'delayed_opening')) {
            return New-CheckAnswer -DayKind $dk -Date $d -Pack $Pack -School $Ctx.School -Intent 'break_dates' -Sources $src
        }
        $what = if ($dk.Kind -eq 'regular') { 'a normal full day' } else { '{0} day ({1})' -f $(if ($dk.Kind -eq 'early_dismissal') { 'an early dismissal' } else { 'a delayed opening' }), $dk.Reason }
        $bl = if ($dk.Kind -eq 'regular') { '' } else { Get-BellLines -Pack $Pack -Ctx $Ctx -DayKind $dk.Kind -Info $dk }
        return New-Answer -Text ('The last school day before that is {0}, {1}.{2}' -f (Format-DateLong $d), $what, $(if ($bl) { "`n$bl" } else { '' })) `
                          -Intent 'break_dates' -Kind 'last_before' -Confidence 0.9 -Sources $src
    }
    return $null
}

function Invoke-Resolver-BreakDates {
    param($Pack, $Rules, $Ctx)
    $before = Get-LastBefore $Pack $Rules $Ctx
    if ($before) { return $before }
    $brk = $Ctx.Break
    if (-not $brk) {
        # "when does school end" style - fall through to last day of school.
        if ($Ctx.Norm -match 'last day') { $brk = 'summer break' }
        elseif ($Ctx.Norm -match 'first day|when (does|do|will) (school|classes) (start|begin|open)') { $brk = '__first__' }
    }

    $today = $Ctx.Today.Date
    $cands = @()

    if ($brk -eq '__first__') {
        foreach ($e in (DA $Pack 'calendar')) {
            if ([string](D $e 'kind') -eq 'first_day') { $cands += $e }
        }
    } else {
        $syn = @()
        if ($brk) { $syn = @(DA (D $Rules 'breaks') $brk) }
        if (-not @($syn).Count) { $syn = @('recess','break') }
        foreach ($e in (DA $Pack 'calendar')) {
            $title = ([string](D $e 'title')).ToLowerInvariant()
            foreach ($s in $syn) {
                if ($title -match [regex]::Escape(([string]$s).ToLowerInvariant())) { $cands += $e; break }
            }
        }
    }

    if (-not @($cands).Count) {
        if (-not (Test-PublishesSchoolSchedule -Pack $Pack)) {
            return New-NoScheduleAnswer -Pack $Pack -Intent 'break_dates'
        }
        $month = D (D $Rules 'breakMonths') ([string]$brk)
        if ($month) { return Get-DaysOffIn -Pack $Pack -Rules $Rules -Ctx $Ctx -Month ([int]$month) -Name ([string]$brk) }
        return New-Answer -Text ("I couldn't find {0} on the published calendar." -f $(if ($brk) { $brk } else { 'that break' })) `
                          -Intent 'break_dates' -Kind 'none' -Confidence 0.4 `
                          -Sources @((Get-DistrictInfo $Pack).Calendar)
    }

    # A break closes the whole district, so the district's own entry is the
    # answer. Without this, a school's "FDR Thanksgiving Feast" or "Single
    # Session Day- Spring Break" outranks the actual recess and a parent is
    # told the wrong week.
    $ends = @()
    if ($brk -eq 'summer break') {
        $ends = @(DA $Pack 'calendar' | Where-Object { [string](D $_ 'kind') -eq 'last_day' -and (Get-YearEdge $_) -eq 'last' -and
            ([string](D $_ 'scope') -eq 'district' -or ($Ctx.School -and @(DA $_ 'schoolIds') -contains [string](D $Ctx.School 'id'))) })
    }
    $districtOnly = @($cands | Where-Object { [string](D $_ 'scope') -eq 'district' })
    $own = @($cands | Where-Object { $Ctx.School -and @(DA $_ 'schoolIds') -contains [string](D $Ctx.School 'id') })
    if (@($districtOnly).Count) { $cands = $districtOnly }
    elseif ($own.Count) { $cands = $own }

    # "Spring break 2028", with this year's calendar in hand.
    $year = Get-NamedYear $Ctx.Norm $Ctx.Today
    $sy = if ($year) { 0 } else { Get-NamedSchoolYear $Ctx.Norm $Ctx.Today }
    if ($year -or $sy) {
        $that = @($cands | Where-Object { Test-InYear ([string](D $_ 'date')) $year $sy })
        if (-not $that.Count) {
            $e = @($cands | Sort-Stable { [string](D $_ 'date') } -Descending)[0]
            $s = Parse-PackDate ([string](D $e 'date'))
            $e2 = Parse-PackDate ([string](D $e 'endDate')); if (-not $e2) { $e2 = $s }
            return New-Answer -Text ("The calendar I have doesn't show that for {0}. What it has is {1}: {2}." -f
                                     $(if ($year) { $year } else { "$sy-$($sy + 1)" }), [string](D $e 'title'), (Format-DateRange $s $e2)) `
                              -Intent 'break_dates' -Kind 'none' -Confidence 0.5 `
                              -Sources @([string](D $e 'url'), (Get-DistrictInfo $Pack).Calendar)
        }
        $cands = $that
    }

    # Prefer the next upcoming one; fall back to the most recent.
    $future = @($cands | Where-Object {
                    $d = Parse-PackDate ([string](D $_ 'endDate'))
                    if (-not $d) { $d = Parse-PackDate ([string](D $_ 'date')) }
                    $d -and $d -ge $today } |
                Sort-Stable { Parse-PackDate ([string](D $_ 'date')) })
    $pick = if (@($future).Count) { $future[0] } else {
        @($cands | Sort-Stable { Parse-PackDate ([string](D $_ 'date')) } -Descending)[0]
    }

    # "Early Dismissal - Last Week of School" names the last day, and runs for
    # five. The day the calendar itself calls the last one is the answer.
    if ($ends.Count -and [string](D $pick 'kind') -ne 'last_day' -and [string](D $pick 'title') -notmatch '\bsummer\b' -and $Ctx.Norm -notmatch "\b$($script:Few)\b") {
        $since = [string](D $pick 'date')
        $until = if ([string]::CompareOrdinal($since.Substring(5), '07') -lt 0) { $since.Substring(0, 4) + '-07-31' } else { $since }
        $real = @($ends | Where-Object { $d = [string](D $_ 'date'); [string]::CompareOrdinal($d, $since) -ge 0 -and [string]::CompareOrdinal($d, $until) -le 0 } |
                  Sort-Stable { [string](D $_ 'date') })
        if ($real.Count) { $pick = $real[0] }
    }

    $s  = Parse-PackDate ([string](D $pick 'date'))
    $e2 = Parse-PackDate ([string](D $pick 'endDate')); if (-not $e2) { $e2 = $s }
    $nDays = [int]($e2 - $s).TotalDays + 1
    $label = [string](D $pick 'title')

    $t = '{0}: {1}' -f $label, (Format-DateRange $s $e2)
    if ($nDays -gt 1) { $t += " ({0} days)" -f $nDays }
    $t += '.'
    # Another school's dates are worth having, and are not this school's.
    if ([string](D $pick 'scope') -ne 'district' -and -not ($Ctx.School -and @(DA $pick 'schoolIds') -contains [string](D $Ctx.School 'id'))) {
        $names = @(foreach ($sc in (DA $Pack 'schools')) {
            if (@(DA $pick 'schoolIds') -notcontains [string](D $sc 'id')) { continue }
            $n = [string](D $sc 'shortName'); if ($n) { $n } else { [string](D $sc 'name') }
        })
        if ($names.Count) {
            $t += ' That is on the calendar of {0}, so check with {1}.' -f (Join-Names $names), $(if ($Ctx.School) { [string](D $Ctx.School 'name') } else { 'your school' })
        }
    }
    $pk = [string](D $pick 'kind')
    if ($e2 -ge $today) {
        $away = [int]($s - $today).TotalDays
        $verb = if ($nDays -gt 1) { 'starts' } else { 'is' }
        $t += $(if ($away -lt 0) { ' It is on now.' } elseif ($away -eq 0) { " That $verb today." }
                elseif ($away -eq 1) { " That $verb tomorrow." } else { " That $verb in $away days." })
        # Nobody returns the day after the last day of school.
        if ($pk -notin @('last_day', 'first_day')) { $t += (Get-ReturnLine -Pack $Pack -From $e2.AddDays(1) -School $Ctx.School) }
    } elseif ($pk -eq 'first_day') {
        $t += " The next school year's first day isn't on the calendar yet."
    }
    return New-Answer -Text $t -Intent 'break_dates' -Kind 'break' -Confidence 0.92 `
                      -Sources @([string](D $pick 'url'), (Get-DistrictInfo $Pack).Calendar)
}

function Get-ReturnLine {
    <# " Students return Tue, Mar 30." and any day off still in the way. #>
    param($Pack, [datetime] $From, $School)
    $back = Get-NextOpenDay -Pack $Pack -From $From -School $School
    if (-not $back) { return '' }
    $say = { param($list) @($list | ForEach-Object { '{0} ({1})' -f (Format-DateShort $_.Date), ($_.Info.Reason -replace '[.!]+$', '') }) -join ', ' }
    $extra = @($back.Off | Where-Object { $_.Info.Kind -ne 'check' }); $unsure = @($back.Off | Where-Object { $_.Info.Kind -eq 'check' })
    $t = ''
    if ($extra.Count) { $t = ' Schools are also closed {0}.' -f (& $say $extra) }
    if ($unsure.Count) { $t += " I can't tell about {0}, so check with the district." -f (& $say $unsure) }
    return $t + (' Students return {0}{1}.' -f (Format-DateShort $back.Date), $(if ($unsure.Count) { ' at the latest' } else { '' }))
}

function Get-DaysOffIn {
    <# No such break on the calendar: the days off that month instead. #>
    param($Pack, $Rules, $Ctx, [int] $Month, [string] $Name)
    $us = [cultureinfo]::GetCultureInfo('en-US')
    $monthName = $us.DateTimeFormat.GetMonthName($Month)
    $slot = Resolve-DateSlot -Norm $monthName.ToLowerInvariant() -Today $Ctx.Today -Rules $Rules -Pack $Pack
    $lines = @()
    for ($d = $slot.Start; $d -le $slot.End; $d = $d.AddDays(1)) {
        $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
        if ($dk.Kind -eq 'closed') { $lines += ('{0} - {1}' -f (Format-DateShort $d), $dk.Reason) }
    }
    $t = 'There is no {0} on the published calendar. ' -f $us.TextInfo.ToTitleCase($Name)
    $t += $(if ($lines.Count) { "Days off in ${monthName}:`n" + ($lines -join "`n") } else { "It lists no days off in $monthName." })
    return New-Answer -Text $t -Intent 'break_dates' -Kind 'none' -Sources @((Get-DistrictInfo $Pack).Calendar) -Confidence 0.7
}

function Invoke-Resolver-BackToSchool {
    <# "When do we go back to school?" #>
    param($Pack, $Rules, $Ctx)
    if (-not (Test-PublishesSchoolSchedule -Pack $Pack)) {
        return New-NoScheduleAnswer -Pack $Pack -Intent 'back_to_school'
    }
    $src = @((Get-DistrictInfo $Pack).Calendar)
    $from = if ($Ctx.Date -and $Ctx.Date.Kind -eq 'day') { $Ctx.Date.Start } else { $Ctx.Today.Date }
    $info = Get-DayKind -Pack $Pack -Date $from -School $Ctx.School
    $back = Get-NextOpenDay -Pack $Pack -From $from -School $Ctx.School
    $key = $from.ToString('yyyy-MM-dd')
    $ahead = {
        param([string] $Kind)
        @(DA $Pack 'calendar' | Where-Object {
            [string](D $_ 'kind') -eq $Kind -and [string](D $_ 'scope') -eq 'district' -and
            [string]::CompareOrdinal([string](D $_ 'date'), $key) -gt 0 } |
          Sort-Stable { [string](D $_ 'date') } | Select-Object -First 1)
    }

    if ($back -and $back.Date -eq $from) {
        # The evening before a day off: they mean after that one.
        if (-not $Ctx.Date) {
            for ($i = 1; $i -lt 5; $i++) {
                $d = $from.AddDays($i)
                if ((Get-DayKind -Pack $Pack -Date $d -School $Ctx.School).Kind -ne 'closed') { continue }
                $was = $Ctx.Date
                $Ctx.Date = New-DateSlot $d $d 'day' ''
                $a = Invoke-Resolver-BackToSchool -Pack $Pack -Rules $Rules -Ctx $Ctx
                $Ctx.Date = $was
                $a.Answer = 'There is {0} today, and no school on {1}. {2}' -f $(if ($info.Kind -eq 'check') { 'an announcement about' } else { 'school' }), (Format-DateLong $d), $a.Answer
                return $a
            }
        }
        # Already in school: they mean after the next break.
        $t = 'There is school {0}.' -f $(if ($from -eq $Ctx.Today.Date) { 'today' } else { 'on ' + (Format-DateLong $from) })
        $next = @(& $ahead 'break')
        if ($next.Count) {
            $s = Parse-PackDate ([string](D $next[0] 'date'))
            $e = Parse-PackDate ([string](D $next[0] 'endDate')); if (-not $e) { $e = $s }
            $t += ' The next break is {0}, {1}.' -f [string](D $next[0] 'title'), (Format-DateRange $s $e)
            $t += (Get-ReturnLine -Pack $Pack -From $e.AddDays(1) -School $Ctx.School)
            $src = @([string](D $next[0] 'url')) + $src
        }
        return New-Answer -Text $t -Intent 'back_to_school' -Kind 'open' -Sources $src -Confidence 0.85
    }
    if (-not $back) {
        $first = @(& $ahead 'first_day')
        if ($first.Count) {
            return New-Answer -Text ('{0}: {1}.' -f [string](D $first[0] 'title'), (Format-DateLong (Parse-PackDate ([string](D $first[0] 'date'))))) `
                              -Intent 'back_to_school' -Kind 'first_day' -Sources @([string](D $first[0] 'url')) -Confidence 0.9
        }
        return New-Answer -Text "The calendar I have doesn't show when school starts again. Check the district calendar." `
                          -Intent 'back_to_school' -Kind 'unknown' -Sources $src -Confidence 0.4
    }
    $unsure = @($back.Off | Where-Object { $_.Info.Kind -eq 'check' }).Count
    $t = 'School is back on {0}{1}.' -f (Format-DateLong $back.Date), $(if ($unsure) { " at the latest. I can't tell about every day before it, so check with the district" } else { '' })
    if ($back.Info.Kind -ne 'regular') {
        $t += ' That is {0} ({1}).' -f $(if ($back.Info.Kind -eq 'early_dismissal') { 'an early dismissal day' } else { 'a delayed opening' }), $back.Info.Reason
    }
    $why = @($back.Off | ForEach-Object { $_.Info.Reason } | Where-Object { $_ } | Select-Object -Unique)
    if ($why.Count) { $t += ' Until then: {0}' -f (Add-TerminalPeriod ($why -join '; ')) }
    if ($info.Entry) { $src = @([string](D $info.Entry 'url')) + $src }
    return New-Answer -Text $t -Intent 'back_to_school' -Kind 'back' -Sources $src -Confidence 0.9 `
                      -SchoolId $(if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' })
}

function Invoke-Resolver-SchoolList {
    <# "How many middle schools are there?" #>
    param($Pack, $Rules, $Ctx)
    $all = @(DA $Pack 'schools' | Where-Object { -not $Ctx.Level -or [string](D $_ 'level') -eq $Ctx.Level })
    if (-not $all.Count) { return Invoke-Resolver-FactSearch -Pack $Pack -Rules $Rules -Ctx $Ctx }
    $info = Get-DistrictInfo $Pack
    $order = @('elementary', 'middle', 'high')
    $found = @($all | ForEach-Object { [string](D $_ 'level') } | Select-Object -Unique)
    $levels = @($order | Where-Object { $found -contains $_ }) + @($found | Where-Object { $order -notcontains $_ })
    $lines = foreach ($l in $levels) {
        $here = @($all | Where-Object { [string](D $_ 'level') -eq $l })
        if ($here.Count -eq 1) { [string](D $here[0] 'name'); continue }
        $names = @($here | ForEach-Object { $sn = [string](D $_ 'shortName'); if ($sn) { $sn } else { [string](D $_ 'name') } })
        '{0}: {1} ({2})' -f (Get-LevelLabel $l $info.LevelLabels), $here.Count, ($names -join ', ')
    }
    $head = if ($Ctx.Level) { '' } else { "{0} lists {1} schools:`n" -f $info.Short, $all.Count }
    return New-Answer -Text ($head + ($lines -join "`n")) -Intent 'school_list' -Kind 'list' -Sources @($info.Site) -Confidence 0.9
}

# ------------------------------------------------------- one named event

function Find-EventSubject {
    <# The meeting this question names, from eventSubjects in the rules. #>
    param([string] $Norm, $Rules)
    $q = $Norm.Replace("'", '')
    foreach ($s in (DA $Rules 'eventSubjects')) { if ([regex]::IsMatch($q, [string](D $s 'ask'))) { return $s } }
    return $null
}

function Get-EventWords {
    <# Words of a "when is the next X" question that say what X is. #>
    param([string] $Norm, $Pack)
    $stop = @($script:QueryStop) + (Get-DistrictInfo $Pack).NameWords +
            @('next','upcoming','time','day','date','start','starts','begin','begins','event','events','any','happening')
    return @(Get-Tokens $Norm | Where-Object { $_.Length -gt 2 -and $stop -notcontains $_ })
}

function Get-EventEntries {
    <# Calendar entries a question about one event could mean, in date order. #>
    param($Pack, $Subject, $Terms, $Ctx)
    if (-not $Subject -and -not @($Terms).Count) { return @() }
    $sid = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
    $every = $Subject -and (D $Subject 'everySchool')
    $rows = @(foreach ($e in (DA $Pack 'calendar')) {
        $title = ([string](D $e 'title')).ToLowerInvariant()
        if ($Subject) {
            if (-not @(DA $Subject 'titles' | Where-Object { Test-ContainsPhrase $title ([string]$_) }).Count) { continue }
        } else {
            if ($script:ScheduleKinds -contains [string](D $e 'kind')) { continue }
            if (@($Terms | Where-Object { -not $title.Contains([string]$_) }).Count) { continue }
        }
        $district = [string](D $e 'scope') -eq 'district'
        if (-not $district -and -not $every -and (-not $sid -or @(DA $e 'schoolIds') -notcontains $sid)) { continue }
        [pscustomobject]@{ E = $e; Date = [string](D $e 'date'); Rank = $(if ($district) { 0 } else { 1 }) }
    })
    # Several schools list the same meeting.
    $seen = @{}
    return @($rows | Sort-Stable Date, Rank | Where-Object {
        $k = if ($every) { $_.Date } else { $_.Date + [string](D $_.E 'title') }
        if ($seen.ContainsKey($k)) { $false } else { $seen[$k] = $true; $true } } | ForEach-Object { $_.E })
}

function Invoke-Resolver-NextEvent {
    param($Pack, $Rules, $Ctx)
    $subject = $Ctx.Subject
    $info = Get-DistrictInfo $Pack
    $today = $Ctx.Today.ToString('yyyy-MM-dd')
    $words = @($Ctx.EventWords)
    $rows = @(Get-EventEntries -Pack $Pack -Subject $subject -Terms @($words | ForEach-Object { Get-StaffStem $_ }) -Ctx $Ctx)
    $endOf = { param($e) $x = [string](D $e 'endDate'); if ($x) { $x } else { [string](D $e 'date') } }
    $when = {
        param($e)
        $s = Parse-PackDate ([string](D $e 'date'))
        $x = Parse-PackDate ([string](D $e 'endDate')); if (-not $x) { $x = $s }
        $at = [string](D $e 'startTime')
        (Format-DateRange $s $x) + $(if ($at) { ' at ' + (Format-Time12 $at) } else { '' })
    }
    $name = if ($subject) { [string](D $subject 'name') } else { '"{0}"' -f ($words -join ' ') }
    $t = ''; $pick = $null
    if ($Ctx.Date) {
        $a = $Ctx.Date.Start.ToString('yyyy-MM-dd'); $b = $Ctx.Date.End.ToString('yyyy-MM-dd')
        $on = @($rows | Where-Object {
            [string]::CompareOrdinal([string](D $_ 'date'), $b) -le 0 -and [string]::CompareOrdinal((& $endOf $_), $a) -ge 0 })
        if ($on.Count) {
            $pick = $on[0]
            $t = @($on | Select-Object -First 5 | ForEach-Object { '{0}: {1}.' -f [string](D $_ 'title'), (& $when $_) }) -join "`n"
        } else {
            $t = 'No {0} is on the calendar for {1}.' -f $name, $(if ($Ctx.Date.Kind -eq 'range') { $Ctx.Date.Phrase } else { Format-DateLong $Ctx.Date.Start })
        }
    }
    $next = @($rows | Where-Object { [string]::CompareOrdinal((& $endOf $_), $today) -ge 0 } | Select-Object -First 1)
    if (-not $pick -and $next.Count) {
        $pick = $next[0]
        if ($t) { $t += ' ' }
        $t += $(if ($subject) { 'The next {0} on the calendar is {1}.' -f $name, (& $when $pick) } else { '{0}: {1}.' -f [string](D $pick 'title'), (& $when $pick) })
        if ($subject -and -not (D $subject 'everySchool')) { $t += ' It is listed as "{0}".' -f [string](D $pick 'title') }
    } elseif (-not $pick) {
        if (-not $t) { $t = 'No {0} is coming up on the calendar.' -f $name }
        $t += $(if ($rows.Count) { ' The last one was {0}.' -f (& $when $rows[-1]) } else { " The school's own calendar or main office may know more." })
    }
    $src = @($(if ($pick) { [string](D $pick 'url') } else { $info.Events }))
    if (-not $pick -and -not $subject -and $words.Count) {
        $page = @(Get-FactMatches -Pack $Pack -Terms $words -School $Ctx.School -Top 1)
        if ($page.Count) {
            $f = $page[0].Fact
            $hay = ([string](D $f 'title') + ' ' + [string](D $f 'text')).ToLowerInvariant()
            if (Test-ContainsPhrase $hay ($words -join ' ')) {
                $t += ' The "{0}" page mentions it.' -f [string](D $f 'title')
                $src = @([string](D $f 'url')) + $src
            }
        }
    }

    # A meeting that moved is announced, and the calendar is often not changed.
    $stop = @($script:QueryStop) + $info.NameWords + @('next')
    $terms = @(Get-Tokens $Ctx.Norm | Where-Object { $_.Length -gt 2 -and $stop -notcontains $_ })
    $news = @(Get-AnnouncementMatches -Pack $Pack -Terms $terms -School $Ctx.School -Top 1)
    if ($news.Count) {
        $p = $news[0]
        $hay = (([string](D $p 'title')) + ' ' + ([string](D $p 'text'))).ToLowerInvariant()
        if (@($terms | Where-Object { Test-ContainsPhrase -Hay $hay -Needle $_ }).Count -ge 2) {
            $t += "`n`n" + ('More recently, on {0}, {1} announced:' -f
                  (Format-AnnouncementDate ([string](D $p 'date'))), $info.Short) + "`n" + [string](D $p 'text')
            $src += $info.Feed
        }
    }
    return New-Answer -Text $t -Intent 'next_event' -Kind $(if ($pick) { 'event' } else { 'none' }) -Sources $src `
                      -Confidence $(if ($pick) { 0.88 } else { 0.5 }) `
                      -SchoolId $(if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' })
}

function Invoke-Resolver-ListOccurrences {
    <#
      "List every early dismissal", "what are all the days off this year".

      Shows the whole school year rather than the next fortnight: a parent
      asking for the list is planning, not checking today.
    #>
    param($Pack, $Rules, $Ctx)

    $kind = $Ctx.ScheduleKind
    $wanted = switch ($kind) {
        'early_dismissal' { @('early_dismissal', 'single_session') }
        'single_session'  { @('single_session') }
        'delayed_opening' { @('delayed_opening') }
        'closed'          { @('closed', 'break', 'no_school_students') }
        default           { @('closed', 'break', 'no_school_students', 'early_dismissal', 'single_session', 'delayed_opening') }
    }
    $label = switch ($kind) {
        'early_dismissal' { 'Early dismissal and single session days' }
        'single_session'  { 'Single session days' }
        'delayed_opening' { 'Delayed openings' }
        'closed'          { 'Days schools are closed' }
        default           { 'Days that are not a normal full day' }
    }

    $sid = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
    $today = $Ctx.Today.Date

    # Schools republish the district's own dates on their own calendars, so a
    # districtwide early dismissal shows up once for the district and again
    # for each of your children's schools. Collapse by date and title, and
    # let the district's copy win.
    $byKey = [ordered]@{}
    # "Holidays in 2028", with this year's calendar in hand.
    $year = Get-NamedYear $Ctx.Norm $Ctx.Today
    $sy = if ($year) { 0 } else { Get-NamedSchoolYear $Ctx.Norm $Ctx.Today }
    $thisYear = if ($today.Month -ge 7) { $today.Year } else { $today.Year - 1 }
    $span = if ($year) { "$year" } elseif ($sy -and $sy -ne $thisYear) { "$sy-$($sy + 1)" } else { '' }
    foreach ($e in (DA $Pack 'calendar')) {
        if (([string](D $e 'kind')) -notin $wanted) { continue }
        if (($year -or $sy) -and -not (Test-InYear ([string](D $e 'date')) $year $sy)) { continue }
        $scope = [string](D $e 'scope')
        if ($scope -ne 'district') {
            if (-not $sid) { continue }
            if ((DA $e 'schoolIds') -notcontains $sid) { continue }
        }
        $s = Parse-PackDate ([string](D $e 'date'))
        if (-not $s) { continue }
        $en = Parse-PackDate ([string](D $e 'endDate')); if (-not $en) { $en = $s }
        $title = [string](D $e 'title')
        $key = ('{0}|{1}' -f $s.ToString('yyyy-MM-dd'), $title.ToLowerInvariant())
        if ($byKey.Contains($key) -and $byKey[$key].Scope -eq 'district') { continue }
        $byKey[$key] = [pscustomobject]@{ S = $s; E = $en; T = $title; Scope = $scope }
    }
    $rows = New-Object System.Collections.ArrayList
    foreach ($v in $byKey.Values) { [void]$rows.Add($v) }

    if (-not $rows.Count) {
        if (-not (Test-PublishesSchoolSchedule -Pack $Pack)) {
            return New-NoScheduleAnswer -Pack $Pack -Intent 'list_occurrences'
        }
        if ($span) {
            return New-Answer -Text ("The calendar I have doesn't list any for {0}. It runs to {1}." -f $span, (Format-DateLong (Get-SchoolYearSpan -Pack $Pack).End)) `
                              -Intent 'list_occurrences' -Kind 'none' -Confidence 0.6 `
                              -Sources @((Get-DistrictInfo $Pack).Calendar)
        }
        return New-Answer -Text "Nothing like that is on the published calendar." `
                          -Intent 'list_occurrences' -Kind 'none' -Confidence 0.5 `
                          -Sources @((Get-DistrictInfo $Pack).Calendar)
    }

    $sorted = @($rows | Sort-Stable S)
    $upcoming = @($sorted | Where-Object { $_.E -ge $today })
    $past = @($sorted | Where-Object { $_.E -lt $today })

    $lines = foreach ($r in $upcoming) {
        $d = if ($r.S -eq $r.E) { Format-DateShort $r.S } else { '{0}-{1}' -f (Format-DateShort $r.S), (Format-DateShort $r.E) }
        '{0} - {1}' -f $d, $r.T
    }

    if ($Ctx.Counting) {
        # They asked for a number, so lead with the number - for the whole
        # year, which is what "in this school year" means, not just what is
        # left. The list that follows is the part they can still plan around.
        $t = "{0}: {1} on {2}." -f $label, @($sorted).Count, $(if ($span) { "the calendar for $span" } else { "this school year's calendar" })
        if (@($upcoming).Count) {
            $t += (" {0} still to come:" -f @($upcoming).Count) + "`n" + ($lines -join "`n")
        } else {
            $t += ' None left.'
        }
        if ($past.Count) { $t += "`n`n({0} already passed.)" -f $past.Count }
        $start = (Get-SchoolYearSpan -Pack $Pack).Start
        $begins = [datetime]::new($(if ($today.Month -ge 7) { $today.Year } else { $today.Year - 1 }), 10, 1)
        if ($start -and $start -gt $begins) {
            $t += "`n`nMy calendar only starts on {0}, so earlier days are not counted." -f (Format-DateLong $start)
        }
    } else {
        $t = "{0} still to come ({1}):" -f $label, @($upcoming).Count
        if (-not @($upcoming).Count) {
            $t = "{0}: none left this school year." -f $label
        } else {
            $t += "`n" + ($lines -join "`n")
        }
        if ($past.Count) { $t += "`n`n({0} already passed this school year.)" -f $past.Count }
    }

    return New-Answer -Text $t -Intent 'list_occurrences' -Kind 'list' -Confidence 0.92 `
                      -Sources @((Get-DistrictInfo $Pack).Calendar) `
                      -SchoolId $sid
}

function Invoke-Resolver-CalendarList {
    param($Pack, $Rules, $Ctx)
    $slot = $Ctx.Date
    if (-not $slot) {
        $s = $Ctx.Today.Date
        $slot = New-DateSlot $s $s.AddDays(13) 'range' 'the next two weeks'
    }
    $sid = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }

    $rows = New-Object System.Collections.ArrayList
    foreach ($e in (DA $Pack 'calendar')) {
        $s = Parse-PackDate ([string](D $e 'date'))
        if (-not $s) { continue }
        $en = Parse-PackDate ([string](D $e 'endDate')); if (-not $en) { $en = $s }
        if ($en -lt $slot.Start -or $s -gt $slot.End) { continue }
        $scope = [string](D $e 'scope')
        if ($scope -ne 'district') {
            if (-not $sid) { continue }
            if ((DA $e 'schoolIds') -notcontains $sid) { continue }
        }
        [void]$rows.Add([pscustomobject]@{ S = $s; E = $en; T = [string](D $e 'title'); K = [string](D $e 'kind') })
    }

    # What has been announced comes first: no calendar has a snow day on it.
    $news = @()
    for ($d = $slot.Start; $d -le $slot.End -and $news.Count -lt 5 -and ($d - $slot.Start).TotalDays -lt 60; $d = $d.AddDays(1)) {
        $dk = Get-DayKind -Pack $Pack -Date $d -School $Ctx.School
        if ($dk.Alert -and $dk.Kind -ne 'regular') { $news += '{0}: {1} - {2}' -f (Format-DateShort $d), $(if ($dk.Kind -eq 'check') { 'check the announcement' } else { $dk.Kind -replace '_', ' ' }), $dk.Reason }
    }
    if (-not $rows.Count -and $news.Count) {
        return New-Answer -Text (("{0}:`n" -f $slot.Phrase) + ($news -join "`n")) -Intent 'calendar_list' -Kind 'list' -Confidence 0.85 -Sources @((Get-DistrictInfo $Pack).Feed)
    }
    if (-not $rows.Count) {
        return New-Answer -Text ("Nothing is listed for {0}." -f $slot.Phrase) -Intent 'calendar_list' `
                          -Kind 'none' -Confidence 0.7 -Sources @((Get-DistrictInfo $Pack).Events)
    }
    $lines = foreach ($r in ($rows | Sort-Stable S | Select-Object -First 12)) {
        $d = if ($r.S -eq $r.E) { Format-DateShort $r.S } else { '{0}-{1}' -f (Format-DateShort $r.S), (Format-DateShort $r.E) }
        '{0}: {1}' -f $d, $r.T
    }
    return New-Answer -Text (("{0}:`n" -f $slot.Phrase) + (($news + @($lines)) -join "`n")) -Intent 'calendar_list' `
                      -Kind 'list' -Confidence 0.85 -Sources @((Get-DistrictInfo $Pack).Events)
}

function Invoke-Resolver-AbsenceReport {
    param($Pack, $Rules, $Ctx)
    $school = $Ctx.School
    $terms = @('absent','absence','attendance','report','phone','call','secretary','email','sick')

    $hits = @(Get-FactMatches -Pack $Pack -Terms $terms -School $school -RequireTags @('absent','attendance','absence') -Top 2)

    if ($school) {
        # Absence procedure is per school, so only that school's own page will
        # do. A district page that merely mentions "call" or "email" - the
        # parent help desk, say - is not an answer to "who do I call about
        # Lincoln", and neither is another school's attendance page.
        $sid = [string](D $school 'id')
        $hits = @($hits | Where-Object { [string](D $_.Fact 'schoolId') -eq $sid })

        if (-not $hits.Count) {
            foreach ($c in (DA $Pack 'contacts')) {
                if ([string](D $c 'schoolId') -ne $sid) { continue }
                $ph = [string](D $c 'phone')
                if (-not $ph) { break }
                $t = "Call the {0} office to report an absence: {1}." -f [string](D $school 'name'), $ph
                $em = @(DA $c 'emails' | Select-Object -First 1)
                if ($em.Count) { $t += " You can also email {0}." -f $em[0] }
                $t += "`nThis is the main office line. Schoolo has no attendance page on file for {0}, though the school may have one." -f [string](D $school 'shortName')
                return New-Answer -Text $t -Intent 'absence_report' -Kind 'contact' -Confidence 0.7 `
                                  -Sources @([string](D $c 'url')) -SchoolId $sid
            }
        }
    } elseif (-not $hits.Count) {
        $hits = @(Get-FactMatches -Pack $Pack -Terms $terms -School $school -Top 2)
    }

    if (-not $hits.Count) {
        # Never a number from somewhere else. This used to fall back to a
        # literal - Edison's switchboard - which for a parent in any other
        # district is not merely useless but wrong, and wrong in a way they
        # would only discover by ringing a stranger.
        $phone = [string](D (D $Pack 'district') 'phone')
        $t = if ($phone) {
            "Report an absence by calling your child's school office. {0}'s main number is {1}." -f
                (Get-DistrictInfo $Pack).Short, $phone
        } else {
            "Report an absence by calling your child's school office. I don't have the office numbers for this district yet - they are on the school's own page."
        }
        return New-Answer -Text $t -Intent 'absence_report' -Kind 'fallback' -Confidence 0.35 `
                          -Sources @((Get-DistrictInfo $Pack).Site)
    }

    $f = $hits[0].Fact
    $excerpt = Get-FactExcerpt -Fact $f -Terms $terms
    $head = if ($school) {
        'To report an absence at {0}:' -f [string](D $school 'name')
    } else {
        'Absences are reported to your child''s own school office. From {0}:' -f [string](D $f 'title')
    }
    $t = "$head`n$excerpt"
    if ($school -and $excerpt -notmatch '\d{3}[-.\s)]+\d{3}[-.\s]\d{4}|@[a-z0-9]') {
        # A page about attendance that gives no number still leaves a parent
        # with nobody to call.
        foreach ($c in (DA $Pack 'contacts')) {
            if ([string](D $c 'schoolId') -ne [string](D $school 'id')) { continue }
            if ([string](D $c 'phone')) { $t += "`nThe main office is {0}." -f [string](D $c 'phone') }
            break
        }
    }
    if (-not $school) {
        $t += "`n`nTell me which school and I'll give you that office's number."
    }
    return New-Answer -Text $t -Intent 'absence_report' -Kind 'fact' -Confidence 0.85 `
                      -Sources @([string](D $f 'url')) `
                      -SchoolId $(if ($school) { [string](D $school 'id') } else { '' })
}

function Invoke-Resolver-ContactInfo {
    param($Pack, $Rules, $Ctx)

    $school = $Ctx.School
    if ($school) {
        $sid = [string](D $school 'id')
        $rec = $null
        foreach ($c in (DA $Pack 'contacts')) {
            if ([string](D $c 'schoolId') -eq $sid) { $rec = $c; break }
        }

        $lines = @([string](D $school 'name'))
        if ($rec) {
            $ph = [string](D $rec 'phone')
            $fx = [string](D $rec 'fax')
            $ad = [string](D $rec 'address')
            if ($ad) { $lines += "Address: $ad" }
            if ($ph) { $lines += "Phone: $ph" }
            if ($fx) { $lines += "Fax: $fx" }

            # Attendance / office numbers beyond the main line are useful too.
            $extra = @(DA $rec 'phones' | Where-Object { $_ -and $_ -ne $ph } | Select-Object -First 2)
            if ($extra.Count) { $lines += 'Also: ' + ($extra -join ', ') }
            $em = @(DA $rec 'emails' | Select-Object -First 2)
            if ($em.Count) { $lines += 'Email: ' + ($em -join ', ') }
        }
        # Only lines that say something. For a district read live there is no
        # address, no phone and no school website, and printing the labels
        # with nothing after them ("Website:") reads as though the app has
        # lost the answer rather than never having had it.
        $surl = [string](D $school 'url')
        if ($surl) { $lines += "Website: $surl" }

        if ($lines.Count -gt 1) {
            return New-Answer -Text ($lines -join "`n") -Intent 'contact_info' -Kind 'school' `
                              -Confidence 0.88 -Sources @($surl) -SchoolId $sid
        }
        # Only a name: say so against the district rather than silently
        # answering about a different office.
        $dphone = [string](D (D $Pack 'district') 'phone')
        $t0 = ($lines -join "`n")
        $t0 += if ($dphone) {
            "`n`n{0}'s main line: {1}" -f (Get-DistrictInfo $Pack).Short, $dphone
        } else {
            "`n`nI don't have the office numbers for this district - they are on the school's own page."
        }
        return New-Answer -Text $t0 -Intent 'contact_info' -Kind 'school_partial' `
                          -Confidence 0.6 -Sources @($surl) -SchoolId $sid
    }

    $dist = D $Pack 'district'
    if ($dist) {
        $lines = @([string](D $dist 'name'))
        $p = [string](D $dist 'phone');   if ($p) { $lines += "Phone: $p" }
        $a = [string](D $dist 'address'); if ($a) { $lines += "Address: $a" }
        $u = [string](D $dist 'url');     if ($u) { $lines += "Website: $u" }
        $t = ($lines -join "`n")
        if (-not $school) {
            $t += "`n`nFor a specific school, name it and I'll give you that office."
        }
        return New-Answer -Text $t -Intent 'contact_info' -Kind 'district' -Confidence 0.85 `
                          -Sources @([string](D $dist 'url'))
    }
    return Invoke-Resolver-FactSearch -Pack $Pack -Rules $Rules -Ctx $Ctx
}

# Question scaffolding, dropped so retrieval and the staff matcher both see
# only topic words. One list, because two copies of it drift apart silently:
# nothing in the contract file compares them.
$script:QueryStop = @('what','when','where','who','how','why','is','are','do','does','did','the','a','an',
          'my','our','i','we','you','to','for','of','in','on','at','it','its','be','can','could',
          'should','would','will','there','their','and','or','if','about','from','me','kid','kids',
          'child','children','son','daughter','school','schools','district','please','tell')

# ================================================================ staff

<#
  Who works at a school.

  Mirrors the staff section of web/engine.js line for line, because the two
  answer the same contract file. The matching, the stemming, the honorific
  list and every sentence of output have to be identical; where they differ,
  tests/questions.jsonl is what notices.

  The pack carries names, job titles and departments only. The directory feed
  these come from also has an email field, and it is read and thrown away on
  the way in - see web/staff.js for the reasoning, which is not the engine's
  to second-guess.
#>

# Words in front of a name that are not part of it. A parent asks about
# "Mrs Abrams"; the roster says "Brooke Abrams".
$script:StaffHonorifics = @('mr', 'mrs', 'ms', 'miss', 'mx', 'dr', 'doctor', 'prof',
                            'professor', 'sir', 'madam', 'maam', 'coach', 'nurse',
                            'principal', 'teacher')

# Role words that say "a person who works here" and nothing more.
#
# These cannot carry a match on their own. "Who teaches science" at a school
# with no science teacher was answering "Alan Reyes is Teacher - Math",
# because "teach" is in every teacher's title and "science" was simply ignored
# once something had matched. Where the question names a subject or a job,
# that is the part that has to be found; these only help rank, and only answer
# by themselves when they are all the question gave ("who are the teachers").
$script:StaffGeneric = @('teach', 'teacher', 'staff', 'work', 'faculty', 'employee',
                         'member', 'people', 'person', 'someone', 'anybody', 'anyone')

function Get-EditDistance {
    <#
      How far apart two words are: the number of single-letter insertions,
      deletions or substitutions that turn one into the other.

      Here because of one letter. A parent asked after "Maria Ramsey"; the
      roster says "Maria Ramsay". Searching 2,105 names found nothing, twice,
      and the honest answer - "no one by that name works here" - was wrong
      about a teacher two corridors away. Exact matching cannot tell a name
      that is absent from a name that is misremembered, and those need
      different answers.

      Gives up as soon as the lengths alone put the words further apart than
      -Max, which is most of the 2,105 comparisons.
    #>
    param([string] $A, [string] $B, [int] $Max)

    $al = $A.Length
    $bl = $B.Length
    if ([Math]::Abs($al - $bl) -gt $Max) { return ($Max + 1) }

    $prev = New-Object 'int[]' ($bl + 1)
    $cur  = New-Object 'int[]' ($bl + 1)
    for ($j = 0; $j -le $bl; $j++) { $prev[$j] = $j }
    for ($i = 1; $i -le $al; $i++) {
        $cur[0] = $i
        for ($j = 1; $j -le $bl; $j++) {
            $cost = if ($A[$i - 1] -ceq $B[$j - 1]) { 0 } else { 1 }
            $a1 = $cur[$j - 1] + 1
            $a2 = $prev[$j] + 1
            $a3 = $prev[$j - 1] + $cost
            $m = $a1
            if ($a2 -lt $m) { $m = $a2 }
            if ($a3 -lt $m) { $m = $a3 }
            $cur[$j] = $m
        }
        $swap = $prev; $prev = $cur; $cur = $swap
    }
    return $prev[$bl]
}

function Get-StaffNearLimit {
    <#
      How wrong a word is allowed to be before it stops being the same name.

      One letter in a short name, two in a long one. Tight on purpose: at two
      letters out of five, "Marsh" would reach "Marsha", "Marsa" and "Harsh",
      and a suggestion that is wrong is worse than no suggestion - the parent
      goes and emails the wrong teacher.
    #>
    param([int] $Len)
    if ($Len -ge 8) { return 2 }
    return 1
}

function Get-StaffNearMisses {
    <#
      People whose name is nearly, but not quite, one of the words asked
      about.

      Only ever consulted once the ordinary match has found nobody, so a
      suggestion cannot displace a real answer - at worst it turns a flat "no"
      into a question. At most three, best first, because a list of six
      possible spellings is no more use than none.
    #>
    param($Pack, $Norm, $School)

    $people = @(Get-StaffFor -Pack $Pack -School $School)
    if (-not $people.Count) { return @() }

    $stop = @($script:QueryStop) + (Get-DistrictInfo $Pack).NameWords
    $toks = @(Get-Tokens $Norm | Where-Object {
        $_.Length -ge 4 -and
        $script:StaffHonorifics -notcontains $_ -and
        $stop -notcontains $_ -and
        $script:StaffGeneric -notcontains $_
    })
    if (-not $toks.Count) { return @() }

    $out = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $people.Count; $i++) {
        $p = $people[$i]
        # Surnames only. First names are interchangeable in a way surnames are
        # not: "Maria" is one letter from "Marta", so asking after Maria
        # Ramsey suggested Marta Villa, a science teacher with nothing to do
        # with anything. A surname one letter out is a misspelling; a first
        # name one letter out is usually a different person.
        $last = ([string](D $p 'last')).ToLowerInvariant()
        if ($last.Length -lt 4) { continue }
        $best = 99
        foreach ($t in $toks) {
            $lim = Get-StaffNearLimit -Len $t.Length
            $d = Get-EditDistance -A $t -B $last -Max $lim
            if ($d -le $lim -and $d -lt $best) { $best = $d }
        }
        if ($best -le 2) {
            [void]$out.Add([pscustomobject]@{ P = $p; D = $best; Idx = $i })
        }
    }
    if (-not $out.Count) { return @() }
    $ranked = @($out | Sort-Stable @{ Expression = 'D' }, @{ Expression = 'Idx' } |
                Select-Object -First 3)
    return @($ranked | ForEach-Object { $_.P })
}

function Get-StaffStem {
    <#
      Enough of a word to match a job title with.

      "Who teaches science" has to reach a title that reads "Teacher -
      Science", and "teaches" shares no whole word with it. Cutting the
      question's word back to its stem gets there without a list of every verb
      form. Deliberately crude, and deliberately the same crude rule in all
      three engines.
    #>
    param([string] $T)
    $s = [string]$T
    if ($s.Length -gt 4 -and $s -match 'ies$')  { return ($s.Substring(0, $s.Length - 3) + 'y') }
    if ($s.Length -gt 5 -and $s -match 'ing$')  { return $s.Substring(0, $s.Length - 3) }
    if ($s.Length -gt 4 -and $s -match 'es$')   { return $s.Substring(0, $s.Length - 2) }
    if ($s.Length -gt 3 -and $s -match 's$' -and $s -notmatch 'ss$') {
        return $s.Substring(0, $s.Length - 1)
    }
    return $s
}

function Get-StaffFor {
    <# The people the question could be about: one school's, or everybody's. #>
    param($Pack, $School)
    $all = @(DA $Pack 'staff')
    if (-not $School) { return @($all) }
    $sid = [string](D $School 'id')
    $mine = @($all | Where-Object { [string](D $_ 'schoolId') -eq $sid })
    if ($mine.Count) { return @($mine) }
    # A roster loaded for a district nobody has crawled carries no school id,
    # because a districtwide directory does not say which school anyone is at.
    # Better to search all of it than to answer "nobody works there".
    return @($all | Where-Object { -not [string](D $_ 'schoolId') })
}

function Get-StaffLine {
    <# How a person reads on one line: "Brooke Abrams - Teacher - English". #>
    param($P)
    $bits = @([string](D $P 'name'))
    $t = [string](D $P 'title')
    $dep = [string](D $P 'department')
    if ($t) { $bits += $t } elseif ($dep) { $bits += $dep }
    return ($bits -join ' - ')
}

function Get-StaffMatches {
    <#
      Who in this list the question is about.

      Two quite different questions arrive here. "Who is Mrs Abrams" names a
      person; "who teaches science" names a job. Both are answered from the
      same rows, so both are scored and the stronger one wins, rather than the
      engine deciding which kind of question it is first and getting it wrong
      on "who is the science teacher".
    #>
    param($Pack, $Norm, $School)

    $people = @(Get-StaffFor -Pack $Pack -School $School)
    if (-not $people.Count) {
        return [pscustomobject]@{ People = @(); ByName = $false }
    }

    $toks = @(Get-Tokens $Norm | Where-Object { $_.Length -gt 1 })
    # Honorifics are dropped from the name side only. They are also job
    # titles: "nurse", "principal" and "teacher" are how a parent asks about
    # somebody whose name they do not know, and stripping them from both sides
    # left "who is the school nurse" matching nothing at all.
    $nameToks = @($toks | Where-Object { $script:StaffHonorifics -notcontains $_ })
    $stop = @($script:QueryStop) + (Get-DistrictInfo $Pack).NameWords
    $roleToks = @($toks |
        Where-Object { $_.Length -gt 2 -and $stop -notcontains $_ } |
        ForEach-Object { Get-StaffStem $_ } |
        Where-Object { $_.Length -gt 2 })
    $specificToks = @($roleToks | Where-Object { $script:StaffGeneric -notcontains $_ })

    $scored = New-Object System.Collections.ArrayList
    foreach ($p in $people) {
        $first = ([string](D $p 'first')).ToLowerInvariant()
        $last  = ([string](D $p 'last')).ToLowerInvariant()
        $full  = ([string](D $p 'name')).ToLowerInvariant()
        $name = 0

        if ($full -and (Test-ContainsPhrase -Hay $Norm -Needle $full)) {
            $name = 100
        }
        elseif ($last.Length -gt 2 -and $nameToks -contains $last) {
            $name = if ($first.Length -gt 2 -and $nameToks -contains $first) { 90 } else { 60 }
        }
        elseif ($first.Length -gt 2 -and $nameToks -contains $first) {
            $name = 25
        }

        $role = 0
        $specificHits = 0
        $title = ([string](D $p 'title')).ToLowerInvariant()
        $dept  = ([string](D $p 'department')).ToLowerInvariant()
        foreach ($t in $roleToks) {
            $add = 0
            if ($title.Contains($t))     { $add = 10 }
            elseif ($dept.Contains($t))  { $add = 8 }
            if (-not $add) { continue }
            $role += $add
            if ($script:StaffGeneric -notcontains $t) { $specificHits++ }
        }
        # The question named a subject or a job: that is the part that has to
        # have been found.
        if ($specificToks.Count -and -not $specificHits) { $role = 0 }

        # The roster position is kept as a tiebreaker. Two people can score
        # identically - "who is mr tate" finds both Tates with nothing to
        # separate them - and Swift's sort is not stable where this one and
        # the browser's are, so without an explicit tiebreaker the three
        # engines would disagree about the order.
        if ($name -or $role) {
            [void]$scored.Add([pscustomobject]@{ P = $p; Name = $name; Role = $role; Idx = $scored.Count })
        }
    }
    if (-not $scored.Count) {
        return [pscustomobject]@{ People = @(); ByName = $false }
    }

    $bestName = ($scored | Measure-Object -Property Name -Maximum).Maximum
    # A name is only a name if it is a surname or better. One shared first
    # name is not enough to answer about a person.
    if ($bestName -ge 60) {
        $hits = @($scored | Where-Object { $_.Name -eq $bestName } |
                  Sort-Stable @{ Expression = 'Role'; Descending = $true },
                                        @{ Expression = 'Idx';  Descending = $false })
        return [pscustomobject]@{ People = @($hits | ForEach-Object { $_.P }); ByName = $true }
    }

    $bestRole = ($scored | Measure-Object -Property Role -Maximum).Maximum
    if (-not $bestRole) {
        return [pscustomobject]@{ People = @(); ByName = $false }
    }
    # "Who is the principal" means the principal, not the first of four
    # assistant principals in the alphabet.
    $deputy = '\b(assistant|asst|vice|deputy)\b'
    $asked = $Norm -match $deputy
    $hits = @($scored | Where-Object { $_.Role -eq $bestRole } |
              Sort-Stable @{ Expression = { if (-not $asked -and [string](D $_.P 'title') -match $deputy) { 1 } else { 0 } } },
                                    @{ Expression = { [string](D $_.P 'name') } },
                                    @{ Expression = 'Idx' })
    return [pscustomobject]@{ People = @($hits | ForEach-Object { $_.P }); ByName = $false }
}

function Test-StaffNamesSomeone {
    <#
      Does the question name a particular person on the roster, first name and
      surname both?

      The routing guard's test, and stricter than the resolver's on purpose. A
      surname by itself is an ordinary word: Edison's staff include a Day, a
      Marsh, a Winter and a Church, so "is there school on a snow day" would
      be dragged off to the staff list by a surname match alone. Requiring
      both halves of a name removes the whole class of accident.
    #>
    param($Pack, $Norm, $School)

    $people = @(Get-StaffFor -Pack $Pack -School $School)
    if (-not $people.Count) { return $false }
    $toks = @(Get-Tokens $Norm |
              Where-Object { $_.Length -gt 1 -and $script:StaffHonorifics -notcontains $_ })
    foreach ($p in $people) {
        $full = ([string](D $p 'name')).ToLowerInvariant()
        if ($full -and (Test-ContainsPhrase -Hay $Norm -Needle $full)) { return $true }
        $first = ([string](D $p 'first')).ToLowerInvariant()
        $last  = ([string](D $p 'last')).ToLowerInvariant()
        if ($first.Length -gt 2 -and $last.Length -gt 2 -and
            $toks -contains $first -and $toks -contains $last) { return $true }
    }
    return $false
}

function Get-StaffContactTail {
    <#
      Where to go for a staff member's email address, and why the app has not
      got it.

      Edison publishes an address for 156 of its 2,105 staff: two elementary
      schools fill the field in, and its high school has set all 275 of its
      entries to "hidden". Carrying the few that exist would mean answering
      for some teachers and not others with no way for a parent to tell which,
      and would mean shipping a list of educators' addresses the district
      could no longer change. The school's own page is current and is theirs.
    #>
    param($Pack, $School)

    $short = (Get-DistrictInfo $Pack).Short
    $lines = @(("I don't carry staff email addresses - most {0} schools do not publish them, and the ones that do keep them on their own page, where they stay current." -f $short))

    $rec = $null
    if ($School) {
        $sid = [string](D $School 'id')
        foreach ($c in (DA $Pack 'contacts')) {
            if ([string](D $c 'schoolId') -eq $sid) { $rec = $c; break }
        }
    }
    $recPhone = if ($rec) { [string](D $rec 'phone') } else { '' }
    $distPhone = [string](D (D $Pack 'district') 'phone')
    if ($recPhone) {
        $lines += ("The {0} office is {1} and will pass on a message." -f [string](D $School 'name'), $recPhone)
    }
    elseif ($distPhone) {
        $lines += ("{0}'s main line is {1}." -f $short, $distPhone)
    }
    if ($School) {
        $surl = [string](D $School 'url')
        if ($surl) { $lines += ("Staff list: {0}" -f $surl) }
    }
    return ($lines -join "`n")
}

function Invoke-Resolver-StaffLookup {
    param($Pack, $Rules, $Ctx)

    $school = $Ctx.School
    $people = @(Get-StaffFor -Pack $Pack -School $school)
    $where = if ($school) { [string](D $school 'name') } else { (Get-DistrictInfo $Pack).Name }
    $sid = if ($school) { [string](D $school 'id') } else { '' }
    $surl = if ($school) { @([string](D $school 'url')) } else { @() }
    $asksContact = [regex]::IsMatch($Ctx.Norm, '\b(e-?mail|email|phone|number|contact|reach|call)\b')

    # Nothing loaded. Said plainly, because it fixes itself: the roster is
    # fetched for the saved school and then answers offline.
    if (-not $people.Count) {
        $t = if ($school) {
            "I haven't got ${where}'s staff list yet. It comes from the school's own directory and needs a connection the first time; after that I can answer from it with no signal."
        } else {
            "Tell me which school and I'll look up who works there."
        }
        return New-Answer -Text $t -Intent 'staff_lookup' -Kind 'no_roster' `
                          -Confidence 0.4 -Sources $surl -SchoolId $sid
    }

    $hit = Get-StaffMatches -Pack $Pack -Norm $Ctx.Norm -School $school

    if (-not @($hit.People).Count) {
        $near = @(Get-StaffNearMisses -Pack $Pack -Norm $Ctx.Norm -School $school)
        $head = "No one matching that is in ${where}'s staff list, and I have all {0} people on it." -f $people.Count
        $lines = @($head)
        if ($near.Count -eq 1) {
            $lines += ''
            $lines += ("Did you mean {0}?" -f (Get-StaffLine $near[0]))
        }
        elseif ($near.Count -gt 1) {
            $lines += ''
            $lines += 'Did you mean one of these?'
            foreach ($q in $near) { $lines += ('- ' + (Get-StaffLine $q)) }
        }
        else {
            # Nothing close either. Then the two things that are actually likely.
            $lines[0] = $head + ' The name may be spelt differently, or they may be at another school.'
        }
        if ($asksContact) {
            $lines += ''
            $lines += (Get-StaffContactTail -Pack $Pack -School $school)
        }
        $kind = if ($near.Count) { 'did_you_mean' } else { 'not_found' }
        $conf = if ($near.Count) { 0.6 } else { 0.55 }
        return New-Answer -Text ($lines -join "`n") -Intent 'staff_lookup' -Kind $kind `
                          -Confidence $conf -Sources $surl -SchoolId $sid
    }

    $hits = @($hit.People)

    if ($hit.ByName) {
        $p = $hits[0]
        $pname = [string](D $p 'name')
        $ptitle = [string](D $p 'title')
        $pdept = [string](D $p 'department')
        $role = if ($ptitle) { $ptitle } else { $pdept }
        $lines = @()
        $opener = if ($role) { "$pname is $role at $where." } else { "$pname is on ${where}'s staff list." }
        $lines += $opener
        if ($ptitle -and $pdept -and -not $ptitle.ToLowerInvariant().Contains($pdept.ToLowerInvariant())) {
            $lines += "Department: $pdept"
        }
        # Two people can share a surname: both get named rather than the app
        # picking one and sounding certain.
        if ($hits.Count -gt 1) {
            $lines += ''
            $lines += ("{0} people there match that name:" -f $hits.Count)
            foreach ($q in @($hits | Select-Object -First 6)) { $lines += ('- ' + (Get-StaffLine $q)) }
        }
        if ($asksContact) {
            $lines += ''
            $lines += (Get-StaffContactTail -Pack $Pack -School $school)
        }
        return New-Answer -Text ($lines -join "`n") -Intent 'staff_lookup' -Kind 'person' `
                          -Confidence 0.85 -Sources $surl -SchoolId $sid
    }

    # "Who is the school nurse" has one answer, and a list of one reads like
    # the app could not quite manage a sentence.
    if ($hits.Count -eq 1) {
        $p = $hits[0]
        $pname = [string](D $p 'name')
        $ptitle = [string](D $p 'title')
        $pdept = [string](D $p 'department')
        $role = if ($ptitle) { $ptitle } else { $pdept }
        $lines1 = @()
        $opener = if ($role) { "$pname is $role at $where." } else { "$pname is on ${where}'s staff list." }
        $lines1 += $opener
        if ($asksContact) {
            $lines1 += ''
            $lines1 += (Get-StaffContactTail -Pack $Pack -School $school)
        }
        return New-Answer -Text ($lines1 -join "`n") -Intent 'staff_lookup' -Kind 'role' `
                          -Confidence 0.85 -Sources $surl -SchoolId $sid
    }

    $shown = @($hits | Select-Object -First 8)
    $lines = @(("{0} people at {1} match:" -f $hits.Count, $where))
    foreach ($p in $shown) { $lines += ('- ' + (Get-StaffLine $p)) }
    if ($hits.Count -gt $shown.Count) {
        $lines += ("...and {0} more." -f ($hits.Count - $shown.Count))
    }
    if ($asksContact) {
        $lines += ''
        $lines += (Get-StaffContactTail -Pack $Pack -School $school)
    }
    return New-Answer -Text ($lines -join "`n") -Intent 'staff_lookup' -Kind 'role' `
                      -Confidence 0.8 -Sources $surl -SchoolId $sid
}

# ========================================================= announcements

<#
  The school's own announcement feed, which the app has always read and
  mostly thrown away. Mirrors the announcements section of web/engine.js.
#>

function Get-AnnouncementKey {
    <# What two posts have to share before they count as the same news. #>
    param($P)
    $t = ([string](D $P 'text')).ToLowerInvariant()
    $t = ([regex]::Replace($t, '\s+', ' ')).Trim()
    if ($t.Length -gt 120) { return $t.Substring(0, 120) }
    return $t
}

function Test-AnnouncementBeats {
    <#
      Of two copies of the same announcement, the one worth keeping.

      The district's own copy wins, because it is the original and it applies
      to every school. Between two of equal standing, the one posted later -
      a repost is usually a correction.
    #>
    param($A, $B)
    $aDistrict = -not [string](D $A 'schoolId')
    $bDistrict = -not [string](D $B 'schoolId')
    if ($aDistrict -ne $bDistrict) { return $aDistrict }
    $aDate = [string](D $A 'date'); $bDate = [string](D $B 'date')
    if ($aDate -ne $bDate) { return ($aDate -gt $bDate) }
    return ([string](D $A 'id') -lt [string](D $B 'id'))
}

function Get-AnnouncementsFor {
    <#
      The posts that could answer this question: one school's, or everybody's.

      Deduplicated, because every school reposts the district's announcements
      under its own feed. Asked what was going on, the app listed the
      December board meeting twice - once from the district and once from
      Woodrow Wilson - which is the same thing the alert layer already
      learned the hard way about snow days.
    #>
    param($Pack, $School)

    $all = @(DA $Pack 'announcements')
    # A district post applies to every school, so it is never filtered out -
    # the alternative is a parent at one school being told there is no news
    # when the district announced something that morning.
    $mine = if ($School) {
        $sid = [string](D $School 'id')
        @($all | Where-Object {
            $s = [string](D $_ 'schoolId')
            (-not $s) -or ($s -eq $sid)
        })
    } else { @($all) }

    $best = @{}
    foreach ($a in $mine) {
        $key = Get-AnnouncementKey $a
        if (-not $key) { continue }
        if (-not $best.ContainsKey($key)) { $best[$key] = $a; continue }
        if (Test-AnnouncementBeats -A $a -B $best[$key]) { $best[$key] = $a }
    }
    # Sorted here rather than left in whatever order the table produced, so
    # the three engines agree on which post is "first" - announcement
    # matching uses position as its last tiebreaker.
    return @($best.Values |
             Sort-Stable @{ Expression = { [string](D $_ 'date') }; Descending = $true },
                                   @{ Expression = { [string](D $_ 'id') } })
}

function Get-AnnouncementMatches {
    <#
      Announcements that mention what was asked about.

      The retrieval half, and the more useful one. "When is the board
      meeting" is not a calendar question - the calendar has no board
      meetings in it - and it is not a page question either. It is in a post
      from last Tuesday, which the app was throwing away.
    #>
    param($Pack, $Terms, $School, [int] $Top = 2)

    $posts = @(Get-AnnouncementsFor -Pack $Pack -School $School)
    if (-not $posts.Count -or -not @($Terms).Count) { return @() }

    $scored = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $posts.Count; $i++) {
        $p = $posts[$i]
        $hay = (([string](D $p 'title')) + ' ' + ([string](D $p 'text'))).ToLowerInvariant()
        $score = 0
        foreach ($t in $Terms) {
            if (Test-ContainsPhrase -Hay $hay -Needle $t) { $score += 3 }
            elseif ($hay.Contains([string]$t)) { $score += 1 }
        }
        if ($score) {
            [void]$scored.Add([pscustomobject]@{ P = $p; Score = $score; Idx = $i; Date = [string](D $p 'date') })
        }
    }
    if (-not $scored.Count) { return @() }

    $ranked = @($scored | Sort-Stable @{ Expression = 'Score'; Descending = $true },
                                                @{ Expression = 'Date';  Descending = $true },
                                                @{ Expression = 'Idx' })
    if ($ranked.Count -gt $Top) { $ranked = @($ranked[0..($Top - 1)]) }
    return @($ranked | ForEach-Object { $_.P })
}

function Format-AnnouncementDate {
    <# "December 16", matching fmtDate(d, {month:'long', day:'numeric'}). #>
    param([string] $Iso)
    [datetime] $d = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($Iso, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture,
                                       [Globalization.DateTimeStyles]::None, [ref]$d)) { return $Iso }
    return ('{0} {1}' -f $d.ToString('MMMM', [cultureinfo]::GetCultureInfo('en-US')), $d.Day)
}

function Invoke-Resolver-Announcements {
    param($Pack, $Rules, $Ctx)

    $school = $Ctx.School
    $posts = @(Get-AnnouncementsFor -Pack $Pack -School $school |
               Sort-Stable @{ Expression = { [string](D $_ 'date') }; Descending = $true },
                                     @{ Expression = { [string](D $_ 'id') } })
    $info = Get-DistrictInfo $Pack
    $where = if ($school) { [string](D $school 'name') } else { $info.Short }
    $sid = if ($school) { [string](D $school 'id') } else { '' }

    if (-not $posts.Count) {
        $t = "I haven't got any recent announcements for ${where}. They come from the school's own feed, which needs a connection - and some weeks there simply are none."
        return New-Answer -Text $t -Intent 'announcements' -Kind 'none' `
                          -Confidence 0.4 -Sources @($info.Feed) -SchoolId $sid
    }

    $shown = @($posts | Select-Object -First 4)
    $head = if ($shown.Count -eq 1) { "The latest for ${where}:" }
            else { "The latest {0} for {1}:" -f $shown.Count, $where }
    $lines = @($head)
    foreach ($p in $shown) {
        $lines += ''
        $lines += ('{0} - {1}{2}' -f (Format-AnnouncementDate ([string](D $p 'date'))), [string](D $p 'title'),
                   $(if ($school -and -not [string](D $p 'schoolId')) { ' (districtwide)' } else { '' }))
    }
    if ($posts.Count -gt $shown.Count) {
        $lines += ''
        $lines += ('{0} older ones as well.' -f ($posts.Count - $shown.Count))
    }
    return New-Answer -Text ($lines -join "`n") -Intent 'announcements' -Kind 'list' `
                      -Confidence 0.8 -Sources @($info.Feed) -SchoolId $sid
}

function Invoke-Resolver-FactSearch {
    param($Pack, $Rules, $Ctx)

    # Drop question scaffolding so retrieval sees the topic words. The same
    # list the staff matcher works from - see $script:QueryStop.
    $stop = @($script:QueryStop) + (Get-DistrictInfo $Pack).NameWords + @('next', 'upcoming')
    $terms = @(Get-Tokens $Ctx.Norm | Where-Object { $_.Length -gt 2 -and $stop -notcontains $_ })
    if (-not $terms.Count) {
        $terms = @(Get-Tokens $Ctx.Norm | Where-Object { $_.Length -gt 2 })
    }
    if (-not $terms.Count) {
        return New-Answer -Text 'Ask me about school hours, closings, the calendar, absences, buses, meals or policies.' `
                          -Intent 'fact_search' -Kind 'empty' -Confidence 0.1
    }

    $hits = @(Get-FactMatches -Pack $Pack -Terms $terms -School $Ctx.School -Top 3)

    # Before giving up, the announcements. "When is the board meeting" is in
    # a post from last Tuesday and on no page anywhere - the district's own
    # site does not list board meetings, it announces them. A crawl of pages
    # can never answer it; the feed can, and the app is already reading it.
    if (-not $hits.Count) {
        $news = @(Get-AnnouncementMatches -Pack $Pack -Terms $terms -School $Ctx.School -Top 2)
        if ($news.Count) {
            $info0 = Get-DistrictInfo $Pack
            $lines = @()
            foreach ($p in $news) {
                if ($lines.Count) { $lines += '' }
                $lines += ('{0} announced this on {1}:' -f $info0.Short,
                           (Format-AnnouncementDate ([string](D $p 'date'))))
                $lines += [string](D $p 'text')
            }
            $sid0 = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
            return New-Answer -Text ($lines -join "`n") -Intent 'announcements' -Kind 'match' `
                              -Confidence 0.7 -Sources @($info0.Feed) -SchoolId $sid0
        }
    }

    if (-not $hits.Count) {
        # Two different answers, because they are two different situations.
        # "I looked and it isn't there" and "nobody has read this district's
        # pages" both end in no answer, but only one of them is the parent's
        # fault for asking oddly.
        $site = (Get-DistrictInfo $Pack).Site
        $where = if ($site) { $site } else { "the district's website" }
        $text = if (@(DA $Pack 'facts').Count) {
            "I couldn't find that in the district's published pages. Try rewording, or check $where"
        } else {
            "I don't have {0}'s pages - only its calendar and its closings. For policies, school hours and office numbers, check {1}." -f
                (Get-DistrictInfo $Pack).Short, $where
        }
        return New-Answer -Text $text `
                          -Intent 'fact_search' -Kind 'none' -Confidence 0.15 `
                          -Sources @((Get-DistrictInfo $Pack).Site)
    }

    $f = $hits[0].Fact
    $excerpt = Get-FactExcerpt -Fact $f -Terms $terms
    $t = ('{0}:' -f [string](D $f 'title')) + "`n" + $excerpt
    $srcs = @([string](D $f 'url'))
    if ($hits.Count -gt 1) {
        $also = @()
        foreach ($h in $hits[1..($hits.Count - 1)]) {
            $also += [string](D $h.Fact 'title')
            $srcs += [string](D $h.Fact 'url')
        }
        $t += "`n`nAlso relevant: " + ($also -join '; ') + '.'
    }

    # A page can be right when it was crawled and wrong this morning. Asked
    # when the board meeting is, the app found the page listing the year's
    # meeting dates - correct, published, and overtaken four days ago by an
    # announcement moving December's from the 22nd to the 17th. The page
    # answer stays, because it is usually the fuller one, and the newer thing
    # is added underneath rather than silently replacing it.
    #
    # Two matched words at least: one is a coincidence, and an unrelated
    # announcement bolted onto a good answer is worse than none.
    $newer = @(Get-AnnouncementMatches -Pack $Pack -Terms $terms -School $Ctx.School -Top 1)
    if ($newer.Count) {
        $p = $newer[0]
        $hay = (([string](D $p 'title')) + ' ' + ([string](D $p 'text'))).ToLowerInvariant()
        $strong = 0
        foreach ($term in $terms) {
            if (Test-ContainsPhrase -Hay $hay -Needle $term) { $strong++ }
        }
        if ($strong -ge 2) {
            $t += "`n`n" + ('More recently, on {0}, {1} announced:' -f
                  (Format-AnnouncementDate ([string](D $p 'date'))), (Get-DistrictInfo $Pack).Short)
            $t += "`n" + [string](D $p 'text')
            $srcs += (Get-DistrictInfo $Pack).Feed
        }
    }

    # Retrieval confidence tracks the margin over the runner-up.
    $conf = [math]::Min(0.8, 0.35 + 0.1 * $hits[0].Score)
    return New-Answer -Text $t -Intent 'fact_search' -Kind 'fact' -Confidence $conf -Sources $srcs
}

# ========================================================= what parents ask

$script:ParentAnswer = 'parent_answer:'

function Find-ParentAnswer {
    <#
      The answer from the rules file's parentAnswers, or $null.

      These are questions the monthly collection cannot answer, because the
      answer sits in a handbook or a fold-out section it does not read. They
      go first: before them, "when does the late bus leave" was answered
      "Saturday is a Saturday, so there is no school".

      TopicId uses that topic whatever the question says: a follow-up like
      "what about JPS?" carries no topic of its own. Mirrors pickParentAnswer
      in web/engine.js.
    #>
    param($Pack, $Rules, $Ctx, [string] $TopicId = '')

    $cfg = D $Rules 'parentAnswers'
    $home_ = [string](D (D $Pack 'district') 'orgId')
    if (-not $cfg -or -not $home_ -or [string](D $cfg 'districtId') -ne $home_) { return $null }
    $q = $Ctx.Norm.Replace("'", '')
    $sid   = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
    $level = if ($Ctx.School) { [string](D $Ctx.School 'level') } else { [string]$Ctx.Level }

    # "Is there school the day after the dance" is about the calendar.
    $ordinary = $false
    foreach ($p in (DA $cfg 'ordinary')) { if ([regex]::IsMatch($q, [string]$p)) { $ordinary = $true; break } }

    foreach ($t in (DA $cfg 'topics')) {
        if ($TopicId) {
            if ([string](D $t 'id') -ne $TopicId) { continue }
        } else {
            if ($ordinary -and -not (D $t 'always')) { continue }
            $hit = $false
            foreach ($p in (DA $t 'patterns')) { if ([regex]::IsMatch($q, [string]$p)) { $hit = $true; break } }
            if (-not $hit) { continue }
            foreach ($p in (DA $t 'not')) { if ([regex]::IsMatch($q, [string]$p)) { $hit = $false; break } }
            if (-not $hit) { continue }
        }
        # Nothing for this school: a later, more general topic may have it.
        foreach ($a in (DA $t 'answers')) {
            $schools = @(DA $a 'schools'); $levels = @(DA $a 'levels')
            if ($schools.Count -and $schools -notcontains $sid) { continue }
            if ($levels.Count -and $levels -notcontains $level) { continue }
            if (-not $Ctx.School -and [regex]::IsMatch([string](D $a 'text'), '\{(school|phone)\}')) { continue }
            return [pscustomobject]@{ Topic = $t; Answer = $a; Id = [string](D $t 'id') }
        }
    }
    return $null
}

function Get-ParentDates {
    <# The next calendar entries whose title has one of these words. #>
    param($Pack, $Ctx, [string[]] $Words)

    $sid = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
    $today = $Ctx.Today.ToString('yyyy-MM-dd')
    $i = 0
    $mine = @(foreach ($e in (DA $Pack 'calendar')) {
        $i++
        $title = ([string](D $e 'title')).ToLowerInvariant()
        if (-not @($Words | Where-Object { $title.Contains($_) }).Count) { continue }
        if ([string](D $e 'scope') -ne 'district' -and (-not $sid -or @(DA $e 'schoolIds') -notcontains $sid)) { continue }
        [pscustomobject]@{ E = $e; Date = [string](D $e 'date'); Idx = $i }
    }) 
    $mine = @($mine | Sort-Stable Date, Idx)
    if (-not $mine.Count) { return '' }
    $line = {
        param($e)
        $d = Format-DateLong (Parse-PackDate ([string](D $e 'date')))
        $at = [string](D $e 'startTime')
        if ($at) { '{0}: {1}, {2}.' -f [string](D $e 'title'), $d, (Format-Time12 $at) }
        else     { '{0}: {1}.' -f [string](D $e 'title'), $d }
    }
    $next = @($mine | Where-Object {
        $end = [string](D $_.E 'endDate'); if (-not $end) { $end = $_.Date }
        [string]::CompareOrdinal($end, $today) -ge 0 } | Select-Object -First 4)
    if ($next.Count) { return (@($next | ForEach-Object { & $line $_.E }) -join "`n") }
    return 'Nothing more is on the calendar right now. The last one was ' + (& $line $mine[-1].E)
}

function Invoke-Resolver-ParentAnswer {
    param($Pack, $Rules, $Ctx, $Found)

    $a = $Found.Answer
    $info = Get-DistrictInfo $Pack
    $sid = if ($Ctx.School) { [string](D $Ctx.School 'id') } else { '' }
    $contact = $null
    if ($sid) { foreach ($c in (DA $Pack 'contacts')) { if ([string](D $c 'schoolId') -eq $sid) { $contact = $c; break } } }
    $phone = [string](D $contact 'phone')
    if (-not $phone) { $phone = [string](D (D $Pack 'district') 'phone') }
    $name = if ($Ctx.School) { [string](D $Ctx.School 'shortName') } else { '' }

    $text = ([string](D $a 'text')).Replace('{school}', $name).Replace('{phone}', $phone)
    $until = [string](D $a 'until')
    $words = @(DA $Found.Topic 'calendar' | ForEach-Object { [string]$_ })
    if ($words.Count -and -not $until) {
        $dates = Get-ParentDates -Pack $Pack -Ctx $Ctx -Words $words
        if ($dates) { $text = $dates + "`n" + $text }
    }
    if ($until -and [string]::CompareOrdinal($Ctx.Today.ToString('yyyy-MM-dd'), $until) -gt 0) {
        $text = "This was true for the 2026-27 school year and may have changed since.`n" + $text
    }

    $sources = @([string](D $a 'url')) + @(DA $a 'more' | ForEach-Object { [string]$_ })
    $source = [string](D $a 'source')
    if ($source) {
        $text += "`nFrom {0}, read {1}." -f $source,
                 (Parse-PackDate ([string](D $a 'read'))).ToString('MMMM d, yyyy', [cultureinfo]::GetCultureInfo('en-US'))
    } else {
        $site = [string](D $contact 'url')
        if (-not $site) { $site = [string](D (D $Pack 'district') 'url') }
        $sources += $site
    }

    # Something the school posted since beats a page read weeks ago.
    $stop = @($script:QueryStop) + $info.NameWords
    $terms = @(Get-Tokens $Ctx.Norm | Where-Object { $_.Length -gt 2 -and $stop -notcontains $_ })
    $heard = @(Get-AnnouncementMatches -Pack $Pack -Terms $terms -School $Ctx.School -Top 1)
    if ($heard.Count) {
        $p = $heard[0]
        $hay = (([string](D $p 'title')) + ' ' + ([string](D $p 'text'))).ToLowerInvariant()
        $strong = @($terms | Where-Object { Test-ContainsPhrase -Hay $hay -Needle $_ }).Count
        if ($strong -ge 2 -or $strong -eq $terms.Count) {
            $text += "`n`n" + ('More recently, on {0}, {1} announced:' -f
                     (Format-AnnouncementDate ([string](D $p 'date'))), $info.Short) + "`n" + [string](D $p 'text')
            $sources += $info.Feed
        }
    }

    return New-Answer -Text $text -Intent 'parent_answer' -Kind 'fact' -Sources $sources `
                      -Confidence $(if (D $a 'notPublished') { 0.6 } else { 0.9 }) -SchoolId $sid
}

# ================================================ before anything else

function Remove-Accents {
    <# "manana" is typed with the accent and without. #>
    param([string] $S)
    return ($S.Normalize([Text.NormalizationForm]::FormD) -replace '[\u0300-\u036f]', '')
}

function Get-QuestionLanguage {
    <# 'es', 'zh', 'other', or '' for a question this app can read. #>
    param([string] $Query, $Rules)
    $cfg = D $Rules 'languages'
    if (-not $cfg) { return '' }
    $raw = $Query.ToLowerInvariant()
    $words = @(Get-Tokens (Remove-Accents $raw))
    $foreign = [regex]::Matches($raw, '[\u0370-\u1dff\u2e80-\ud7ff\uf900-\ufaff]').Count
    if ($foreign -ge 2 -and $foreign -ge $words.Count) {
        if ($raw -match '[\u4e00-\u9fff]' -and $raw -notmatch '[\u3040-\u30ff\uac00-\ud7af]') { return 'zh' }
        return 'other'
    }
    if ($raw -match '[\u1ea0-\u1eff]') { return 'other' }
    $english = @(DA $cfg 'english'); $spanish = @(DA $cfg 'spanish'); $weak = @(DA $cfg 'weak')
    if (@($words | Where-Object { $english -contains $_ }).Count) { return '' }
    $hits = @($words | Where-Object { $spanish -contains $_ })
    if ($hits.Count -ge 2 -and $hits.Count * 2 -ge $words.Count -and
        @($hits | Where-Object { $weak -notcontains $_ }).Count) { return 'es' }
    return ''
}

function Get-SafetyAnswer {
    <#
      Somebody who may be in danger, or may hurt themselves. The app is a
      calendar with a question box, and children use it too, so this goes
      ahead of every other answer, in every district. The words are in the
      rules file. $null for everything else.
    #>
    param([string] $Query, $Rules)
    $cfg = D $Rules 'safety'
    if (-not $cfg) { return $null }
    $raw = $Query.ToLowerInvariant()
    $q = (Normalize-Query (Remove-Accents $raw)).Replace("'", '')
    $hit = {
        param($G)
        foreach ($p in (DA $G 'patterns')) { if ([regex]::IsMatch($q, [string]$p)) { return $true } }
        foreach ($w in (DA $G 'raw')) { if ($raw.Contains([string]$w)) { return $true } }
        return $false
    }
    $group = $null
    if (& $hit (D $cfg 'selfHarm')) { $group = D $cfg 'selfHarm' }
    elseif (-not [regex]::IsMatch($q, [string](D $cfg 'not')) -and (& $hit (D $cfg 'danger'))) { $group = D $cfg 'danger' }
    if (-not $group) { return $null }
    $t = [string](D $group 'text')
    if ((Get-QuestionLanguage -Query $Query -Rules $Rules) -eq 'es' -or $q -match '\bquier[oe]\b') {
        $t = [string](D $cfg 'es') + "`n`n" + $t
    }
    return New-Answer -Text $t -Intent 'safety' -Kind 'safety' -Confidence 1.0
}

function Remove-DatePhrase {
    <# The question with the words for its day taken out. #>
    param([string] $Norm, [string] $Phrase)
    if (-not $Phrase) { return $Norm }
    $pat = '(^|[^a-z0-9])' + ([regex]::Replace([regex]::Escape($Phrase).Replace('\ ', '\s+'), 's(?=$|\\s)', "'?s'?")) + '(?=[^a-z0-9]|$)'
    return ([regex]::new($pat).Replace($Norm, '$1 ', 1) -replace '\s+', ' ').Trim()
}

# ================================================================ entry point

function Invoke-Query {
    <#
    .SYNOPSIS
        Answers one parent question against the knowledge pack.
    .PARAMETER Today
        Injected "now" so behaviour is reproducible in tests.
    .PARAMETER DefaultSchoolId
        The school saved in app settings; used when the question names none.
    #>
    param(
        [Parameter(Mandatory)] $Pack,
        [Parameter(Mandatory)] $Rules,
        [Parameter(Mandatory)][AllowEmptyString()][string] $Query,
        [datetime] $Today = (Get-Date),
        [string] $DefaultSchoolId = '',
        # What the last question resolved to, so a follow-up can lean on it.
        # @{ Resolver; DateStart; DateEnd; DateIsRange; DatePhrase; SchoolId }
        $Previous = $null
    )

    $urgent = Get-SafetyAnswer -Query $Query -Rules $Rules
    if ($urgent) {
        Add-Member -InputObject $urgent -NotePropertyName debug -NotePropertyValue ([pscustomobject]@{ resolver = 'safety'; dateSlot = ''; schoolSlot = ''; levelSlot = ''; scheduleSlot = ''; breakSlot = '' }) -Force
        return $urgent
    }
    $lang = Get-QuestionLanguage -Query $Query -Rules $Rules
    if ($lang) {
        $a = New-Answer -Text ([string](D (D $Rules 'languages') $lang)) -Intent 'language' -Kind $lang `
                        -Sources @((Get-DistrictInfo $Pack).Site) -Confidence 0.9
        Add-Member -InputObject $a -NotePropertyName debug -NotePropertyValue ([pscustomobject]@{ resolver = 'language'; dateSlot = ''; schoolSlot = ''; levelSlot = ''; scheduleSlot = ''; breakSlot = '' }) -Force
        return $a
    }

    $norm = Normalize-Query $Query
    if (-not $norm) {
        return New-Answer -Text ('Ask me anything about {0} - hours, closings, the calendar, absences.' -f
                                 (Get-DistrictInfo $Pack).AllSchools) `
                          -Intent 'empty' -Confidence 0.0
    }

    $slip = Get-NoSuchDate -Norm $norm -Today $Today.Date -Rules $Rules
    if ($slip) {
        $a = New-Answer -Text $slip -Intent 'no_such_date' -Kind 'none' -Confidence 0.9
        Add-Member -InputObject $a -NotePropertyName debug -NotePropertyValue ([pscustomobject]@{ resolver = 'no_such_date'; dateSlot = ''; schoolSlot = ''; levelSlot = ''; scheduleSlot = ''; breakSlot = '' }) -Force
        return $a
    }

    # The day first: "MLK Day" is a holiday, not a question about MLK school.
    $usual = $null
    if ($DefaultSchoolId) {
        foreach ($s in (DA $Pack 'schools')) {
            if ([string](D $s 'id') -eq $DefaultSchoolId) { $usual = $s; break }
        }
    }
    $named = Resolve-SchoolSlot -Norm $norm -Pack $Pack
    $date = Resolve-DateSlot -Norm $norm -Today $Today.Date -Rules $Rules -Pack $Pack -School $(if ($named) { $named } else { $usual })
    $rest = if ($date) { Remove-DatePhrase -Norm $norm -Phrase $date.Phrase } else { $norm }
    $school = if ($date -and $date.Holiday) { Resolve-SchoolSlot -Norm $rest -Pack $Pack } else { $named }

    # "When do middle schools get out", from a parent whose saved school is an
    # elementary: the question is about the middle schools, and the saved
    # school's half day is not theirs.
    $level = Resolve-LevelSlot -Norm $norm -Rules $Rules
    if (-not $school -and (Test-FitsLevel $usual $level)) { $school = $usual }

    # The Early Learning Center is not "early" anything.
    $plainNorm = [regex]::Replace($norm, '(^|[^a-z])early (learning|childhood)(?![a-z])', '$1$2')
    $ctx = [pscustomobject]@{
        Query        = $Query
        Norm         = $norm
        Today        = $Today.Date
        School       = $school
        Level        = $level
        Levels       = $null
        Date         = $date
        ScheduleKind = (Resolve-ScheduleKindSlot -Norm $plainNorm -Rules $Rules)
        Break        = (Resolve-BreakSlot        -Norm $norm -Rules $Rules)
        Counting     = (Test-AsksForCount        -Norm $norm)
        Subject      = (Find-EventSubject        -Norm $norm -Rules $Rules)
        EventWords   = @(Get-EventWords          -Norm $rest -Pack $Pack)
    }

    # ---- follow-ups
    # "Is there school tomorrow?" then "what time?" is one conversation, not
    # two unrelated questions. A follow-up borrows whatever the last question
    # settled and the new one leaves out.
    $isFollowUp = Test-FollowUp -Norm $norm
    if ($Previous) {
        # "and the 27th?" means the 27th of the month we were just discussing.
        if (-not $ctx.Date -and $Previous.DateStart) {
            $m = [regex]::Match($norm, '(?:^|[^0-9])(\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])')
            if ($m.Success) {
                $prev = [datetime]$Previous.DateStart
                $day = [int]$m.Groups[1].Value
                try {
                    $cand = (Get-Date -Year $prev.Year -Month $prev.Month -Day $day).Date
                    if ($cand.Day -eq $day) {
                        $ctx.Date = New-DateSlot $cand $cand 'day' $m.Groups[1].Value
                    }
                } catch { }
            }
        }
        if (-not $ctx.Date -and $isFollowUp -and $Previous.DateStart) {
            $ctx.Date = New-DateSlot ([datetime]$Previous.DateStart) ([datetime]$Previous.DateEnd) `
                        $(if ($Previous.DateIsRange) { 'range' } else { 'day' }) ([string]$Previous.DatePhrase)
        }
        if (-not $ctx.School -and [string]$Previous.SchoolId) {
            foreach ($s in (DA $Pack 'schools')) {
                if ([string](D $s 'id') -eq [string]$Previous.SchoolId) {
                    if (Test-FitsLevel $s $level) { $ctx.School = $s }
                    break
                }
            }
        }
    }

    if (-not $ctx.Date) {
        $m = [regex]::Match($norm, '(?:^|[^a-z0-9])the (\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])(?!\s+(?:grade|grader|period|street|st|ave|avenue|quarter|marking|day|week|time|floor|annual)s?(?![a-z]))')
        $d = if ($m.Success) { Get-NextDayOfMonth ([int]$m.Groups[1].Value) $ctx.Today } else { $null }
        if ($d) { $ctx.Date = New-DateSlot $d $d 'day' ('the {0}' -f [int]$m.Groups[1].Value) }
    }

    $scores = Get-IntentScores -Norm $plainNorm -Rules $Rules
    $top = if (@($scores).Count) { $scores[0] } else { $null }

    # Slot evidence disambiguates intents that share vocabulary. A named break
    # ("spring break") is a break question even if "when" also scored
    # next_occurrence; "next" with a schedule kind is next_occurrence.
    $resolver = if ($top -and $top.Score -ge 3.0) { $top.Resolver } else { 'fact_search' }

    # "What about Tuesday?" carries no topic of its own - it means whatever the
    # last question meant. Borrow only when this question showed no intent at
    # all: "what time?" names its own topic and should give the times for the
    # day we were discussing, not repeat the whole answer.
    if ($isFollowUp -and $Previous -and [string]$Previous.Resolver -and
        -not (Test-NamesOwnTopic -Norm $norm -Pack $Pack -Rules $Rules)) {
        if (-not $top -or $top.Score -lt 3.0) { $resolver = [string]$Previous.Resolver }
    }

    # Asking what the rules ARE is a different question from asking what today
    # is. "What is the snow day policy" was being answered "yes, school is
    # open today" - it matched on "school" and "snow" and then had no date.
    if ($norm -match '\b(policy|policies|procedure|protocol|rules? (for|about|on)|how does .{0,20}work)\b' -and -not $ctx.Date) {
        $resolver = 'fact_search'
    }

    # "Thanksgiving next year" is not the next thing on the calendar.
    $upNext = $norm -replace '(?<![a-z])next (school )?(year|month|week|(?:mon|tues?|wed(?:nes)?|thu(?:rs?)?|fri|satur|sun)(?:day)?)(?![a-z])', ''
    if ($ctx.Break -and $upNext -notmatch '(?<![a-z])next(?![a-z])') { $resolver = 'break_dates' }
    elseif ($resolver -eq 'next_occurrence' -and $ctx.Date -and $upNext -ne $norm -and $upNext -notmatch '(?<![a-z])next(?![a-z])') {
        if ($ctx.Date.Kind -eq 'day') {
            $resolver = if ($norm -match '\bwhat time\b|\bhow (early|late)\b|\bwhen (do|does|will|is|are)\b.*\b(out|start|begin|end|over|open|dismiss\w*|finish)\b') { 'bell_times' }
                        elseif ($ctx.ScheduleKind -and $ctx.ScheduleKind -ne 'closed') { 'day_schedule' } else { 'school_status' }
        } elseif (-not $isFollowUp) { $resolver = 'day_schedule' }
    }
    elseif ($norm -match '(?<![a-z])(next|upcoming)(?![a-z])' -and $ctx.ScheduleKind -and -not $ctx.Date) {
        $resolver = 'next_occurrence'
    }

    # Counting or enumerating is the list question, however it is worded.
    # Without this, "how many early dismissal days are in this school year"
    # landed on day_schedule, found no date and answered about today. The word
    # list in the rules will always miss a phrasing; this does not, because it
    # keys off the shape of the question, not its vocabulary.
    if ($resolver -in $script:OneDayResolvers -and -not $ctx.Date) {
        if (((Test-AsksForAll -Norm $norm) -or (Get-NamedYear $norm $ctx.Today) -or (Get-NamedSchoolYear $norm $ctx.Today)) -and
            ($ctx.ScheduleKind -or [regex]::IsMatch($norm, $script:MultiDaySubject))) {
            $resolver = 'list_occurrences'
        }
        elseif (Test-AsksForCount -Norm $norm) {
            # Counting something that is not on the calendar - "how many
            # schools are in the district", "how many students go to edison
            # high". Still not a question about today, and school_status was
            # answering it "Saturday, November 21 is a Saturday, so there is
            # no school."
            $resolver = 'fact_search'
        }
    }

    # "What about Friday", "when is MLK Day": a day and nothing else is a
    # question about that day.
    # ("Next month" reads as "the next one", and "teachers convention" as a
    # question about teachers.)
    $dayOnly = switch ($resolver) {
        'fact_search'     { -not $top -or $top.Score -lt 3.0 }
        'next_occurrence' { -not $ctx.ScheduleKind }
        'staff_lookup'    { $ctx.Date -and $ctx.Date.Holiday }
        default           { $false }
    }
    if ($dayOnly -and $ctx.Date -and
        -not ($rest -and (Test-NamesOwnTopic -Norm $rest -Pack $Pack -Rules $Rules)) -and
        -not ($isFollowUp -and $Previous -and [string]$Previous.Resolver)) {
        $resolver = if ($ctx.Date.Kind -eq 'range') { 'calendar_list' } else { 'school_status' }
    }

    # Questions told apart by their shape. See shapes in the rules.
    $shapes = D $Rules 'shapes'
    $bare = $norm.Replace("'", '')
    $quiet = @('fact_search', 'school_status', 'calendar_list', 'bell_times', 'day_schedule', 'list_occurrences', 'next_occurrence')
    $goBack = $false
    foreach ($p in (DA $shapes 'backToSchool')) { if ([regex]::IsMatch($bare, [string]$p)) { $goBack = $true; break } }
    $listOf = [string](D $shapes 'schoolList'); $notHours = [string](D $shapes 'notHours')
    if ($resolver -ne 'break_dates' -and $goBack) {
        $resolver = 'back_to_school'
    } elseif ($listOf -and [regex]::IsMatch($bare, $listOf) -and @(DA $Pack 'schools').Count) {
        $resolver = 'school_list'
    } elseif ($ctx.Subject -and -not $ctx.Break -and $resolver -notin @('contact_info', 'staff_lookup') -and
              ($ctx.Date -or $norm -match '\b(when|next|upcoming|time|day|date)\b')) {
        $resolver = 'next_event'
    } elseif ($norm -match '\b(next|upcoming)\b' -and -not $ctx.Date -and -not $ctx.ScheduleKind -and -not $ctx.Break -and
              $resolver -in $quiet) {
        # "The next spirit week" is never a question about school today.
        if ($ctx.EventWords.Count) {
            if ($norm -match '\b(when|what (day|date|time))\b|^(is there|the next|next|upcoming)\b(?! steps?\b)') { $resolver = 'next_event' }
            elseif ($resolver -ne 'calendar_list') { $resolver = 'fact_search' }
        } elseif ($norm -match '\bevents?\b') { $resolver = 'calendar_list' }
    } elseif (-not $ctx.ScheduleKind -and -not $ctx.Break -and $notHours -and [regex]::IsMatch($bare, $notHours) -and
              ($resolver -eq 'bell_times' -or ($resolver -eq 'break_dates' -and $norm -match '\bwhat time\b'))) {
        $resolver = if ($resolver -eq 'bell_times') { 'next_event' } else { 'fact_search' }
    } elseif ($norm -match '\b(first|last) day of (school|classes|the school year)\b|\bwhen (does|do|will) (school|classes) (start|begin|open)\b.*\b(august|september|next (school )?year)\b') {
        $resolver = 'break_dates'
    } elseif ($resolver -eq 'day_schedule' -and -not $ctx.Date -and $ctx.ScheduleKind -and $norm -match '\b(schedule|hours|times)\b') {
        $resolver = 'bell_times'
    }

    # A question that names a member of staff is about that person, whatever
    # else it is worded like. "What is Maria Ramsey's email" reaches here as
    # fact_search, because no word list can hold every name in a district;
    # the roster can, so it is asked. Only the two buckets that mean "no
    # better idea" are overridden - a question that already resolved to the
    # calendar or the bell times keeps its answer.
    # "Do we have Monday off", "is Monday a holiday"
    if ($resolver -eq 'fact_search' -and $ctx.Date -and -not $ctx.Date.Holiday -and $norm -match '\boff\b|\bholiday\b|\bhave (any )?(school|classes)\b') { $resolver = 'school_status' }
    # "Is there a delay today", "any closings", "did they cancel school"
    if ($resolver -in @('fact_search', 'school_status', 'day_schedule', 'calendar_list') -and -not ($ctx.Date -and $ctx.Date.Kind -eq 'range') -and
        $norm -match '\b(delays?|delayed|closings?|closures?|(cancel|cancelled|canceled|call off|called off|calling off) (school|class|classes)|(school|classes) (\w+ )?(cancelled|canceled|called off))\b' -and
        $norm -notmatch '\b(how|why|who|where|when|what|list|next|last|policy|policies|procedures?|notif\w*|find out|number|hotline|text|alerts?|times?|hours|roads?|streets?|bus|buses|library|office|offices|permanent\w*|disabilit\w*|speech|development\w*|learning|ever|usually|many)\b') {
        if ($norm -match '\bdelay') { $ctx.ScheduleKind = 'delayed_opening'; $resolver = 'day_schedule' } else { $resolver = 'school_status' }
    }
    if ($resolver -eq 'day_schedule' -and -not $ctx.Date -and $norm -match '\bwhat happens\b|\bwhat time\b|^when (?:do|does)\b') { $resolver = 'bell_times' }
    if ($norm -match '\blast (?:school |full )?day\b.*\b(?:before|until)\b') { $resolver = 'break_dates' }
    elseif ($norm -match '^(?:what|which) day (?:does|do|will|is) (?:the )?(?:school|classes|school year)(?: year)? (?:end|over|let out|get out|finish)') { $ctx.Break = 'summer break'; $resolver = 'break_dates' }
    # "Is the day before Thanksgiving a half day" is about that day.
    elseif ($resolver -eq 'break_dates' -and $ctx.Date -and $ctx.Date.Kind -eq 'day' -and $ctx.Date.Phrase -match '^day (?:before|after) ' -and $norm -notmatch '^when\b') {
        $resolver = if ($ctx.ScheduleKind -and $ctx.ScheduleKind -ne 'closed') { 'day_schedule' } elseif ($norm -match '\bwhat time\b') { 'bell_times' } else { 'school_status' }
    }
    if ($resolver -in @('school_status', 'day_schedule', 'fact_search') -and -not $ctx.Date -and $norm -match '\b(?:during|in|over) (?:the )?summer\b' -and
        $norm -match '\bschool\b' -and $norm -match '^(?:is|do|does|are|will)\b') { $ctx.Break = 'summer break'; $resolver = 'break_dates' }
    if ($resolver -eq 'fact_search' -and $ctx.Date -and $ctx.Date.Holiday -and $norm -match '\boff\b|\bholiday\b') { $resolver = 'school_status' }
    if ($resolver -eq 'fact_search' -and $ctx.Date -and $ctx.Date.Kind -ne 'day' -and $norm -match '\bfull week\b') { $resolver = 'school_status' }
    # "When does JPS get out", "what time is early release today"
    $plainly = $false; $dayTimes = [string](D $shapes 'dayTimes'); $notDay = [string](D $shapes 'notDayTimes')
    if ($dayTimes -and [regex]::IsMatch($bare, $dayTimes) -and -not [regex]::IsMatch($bare, $notDay) -and -not [regex]::IsMatch($bare, $notHours) -and
        -not $ctx.Break -and -not $ctx.Subject -and -not ($ctx.Date -and $ctx.Date.Kind -eq 'range') -and
        ($school -or $level -or $norm -match '\b(schools?|kids?|son|daughter|child|children|students?|they|he|she|classes|elementary|early (release|dismissal))\b')) {
        $resolver = 'bell_times'; $plainly = $true
    } elseif ($resolver -in @('fact_search', 'school_status', 'day_schedule') -and $norm -match '^(is|will) there\b.{0,20}\bearly (release|dismissal)\b') {
        $resolver = 'day_schedule'; $plainly = $true
    }
    # "What time does preschool start": the schools that are one.
    if ($resolver -eq 'bell_times' -and $norm -match '\b(pre-?k|pre school|preschool)\b') {
        $isOne = '\b(preschool|early (learning|childhood))\b'
        $own = @(DA $Pack 'schools' | Where-Object { [string](D $_ 'name') -match $isOne })
        if ($own.Count -and -not ($ctx.School -and [string](D $ctx.School 'name') -match $isOne)) {
            $ctx.School = $null; $ctx.Levels = @($own | ForEach-Object { [string](D $_ 'level') })
        }
    }
    # "Do I need to send my kid on Monday"
    if ($norm -match '^(?:do|does|should|can|am) i (?:(?:need|have|supposed) to |still )*(?:send|bring|take|drop off) (?:my |the |our )?(?:kids?|child|children|son|daughter)(?: (?:in|to school|off))*(?: (?:on|for|this|next|today|tomorrow|(?:mon|tues|wednes|thurs|fri)day))*$') { $resolver = 'school_status'; $plainly = $true }
    if ($norm -match '\bnext (school day|day of (school|classes)|long weekend)\b|\bwhen is school next\b') { $resolver = 'next_occurrence' }
    if (($resolver -eq 'fact_search' -or $resolver -eq 'contact_info') -and
        (Test-StaffNamesSomeone -Pack $Pack -Norm $norm -School $ctx.School)) {
        $resolver = 'staff_lookup'
    }

    # What parents ask and the collection misses. A follow-up that names no
    # topic keeps the last one: "late bus?" then "what about JPS?".
    $keep = ''
    if ($Previous -and $isFollowUp -and ([string]$Previous.Resolver).StartsWith($script:ParentAnswer) -and
        -not (Test-NamesOwnTopic -Norm $norm -Pack $Pack -Rules $Rules)) {
        $keep = ([string]$Previous.Resolver).Substring($script:ParentAnswer.Length)
    }
    $parent = $null
    if (-not $plainly -and -not (Test-StaffNamesSomeone -Pack $Pack -Norm $norm -School $ctx.School)) {
        $parent = Find-ParentAnswer -Pack $Pack -Rules $Rules -Ctx $ctx -TopicId $keep
    }
    if ($parent) { $resolver = $script:ParentAnswer + $parent.Id }
    elseif ($resolver.StartsWith($script:ParentAnswer)) { $resolver = 'fact_search' }

    $ans = if ($parent) { Invoke-Resolver-ParentAnswer -Pack $Pack -Rules $Rules -Ctx $ctx -Found $parent }
    else { switch ($resolver) {
        'school_status'   { Invoke-Resolver-SchoolStatus  -Pack $Pack -Rules $Rules -Ctx $ctx }
        'day_schedule'    { Invoke-Resolver-DaySchedule   -Pack $Pack -Rules $Rules -Ctx $ctx }
        'bell_times'      { Invoke-Resolver-BellTimes     -Pack $Pack -Rules $Rules -Ctx $ctx }
        'next_occurrence' { Invoke-Resolver-NextOccurrence -Pack $Pack -Rules $Rules -Ctx $ctx }
        'break_dates'     { Invoke-Resolver-BreakDates    -Pack $Pack -Rules $Rules -Ctx $ctx }
        'calendar_list'   { Invoke-Resolver-CalendarList  -Pack $Pack -Rules $Rules -Ctx $ctx }
        'list_occurrences'{ Invoke-Resolver-ListOccurrences -Pack $Pack -Rules $Rules -Ctx $ctx }
        'absence_report'  { Invoke-Resolver-AbsenceReport -Pack $Pack -Rules $Rules -Ctx $ctx }
        'contact_info'    { Invoke-Resolver-ContactInfo   -Pack $Pack -Rules $Rules -Ctx $ctx }
        'staff_lookup'    { Invoke-Resolver-StaffLookup  -Pack $Pack -Rules $Rules -Ctx $ctx }
        'announcements'   { Invoke-Resolver-Announcements -Pack $Pack -Rules $Rules -Ctx $ctx }
        'back_to_school'  { Invoke-Resolver-BackToSchool -Pack $Pack -Rules $Rules -Ctx $ctx }
        'school_list'     { Invoke-Resolver-SchoolList   -Pack $Pack -Rules $Rules -Ctx $ctx }
        'next_event'      { Invoke-Resolver-NextEvent    -Pack $Pack -Rules $Rules -Ctx $ctx }
        default           { Invoke-Resolver-FactSearch    -Pack $Pack -Rules $Rules -Ctx $ctx }
    } }

    # Expose the slots for debugging and for the app's "why this answer" view.
    Add-Member -InputObject $ans -NotePropertyName debug -NotePropertyValue ([pscustomobject]@{
        resolver     = $resolver
        topIntent    = $(if ($top) { $top.Id } else { '' })
        topScore     = $(if ($top) { $top.Score } else { 0 })
        dateSlot     = $(if ($ctx.Date) { '{0}..{1} ({2})' -f $ctx.Date.Start.ToString('yyyy-MM-dd'), $ctx.Date.End.ToString('yyyy-MM-dd'), $ctx.Date.Phrase } else { '' })
        schoolSlot   = $(if ($ctx.School) { [string](D $ctx.School 'id') } else { '' })
        levelSlot    = [string]$ctx.Level
        scheduleSlot = [string]$ctx.ScheduleKind
        breakSlot    = [string]$ctx.Break
        followUp     = $isFollowUp
    }) -Force

    # Handed back to the caller to pass in as -Previous next time.
    Add-Member -InputObject $ans -NotePropertyName context -NotePropertyValue ([pscustomobject]@{
        Resolver    = $resolver
        DateStart   = $(if ($ctx.Date) { $ctx.Date.Start } else { $null })
        DateEnd     = $(if ($ctx.Date) { $ctx.Date.End } else { $null })
        DateIsRange = $(if ($ctx.Date) { $ctx.Date.Kind -eq 'range' } else { $false })
        DatePhrase  = $(if ($ctx.Date) { $ctx.Date.Phrase } else { '' })
        SchoolId    = $(if ($ctx.School) { [string](D $ctx.School 'id') } else { '' })
    }) -Force
    return $ans
}
