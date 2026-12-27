<#
  Alerts.ps1 - reads emergency closings out of the district's public live feed.

  This is the reference implementation; ios/EdisonParent/AlertMonitor.swift is
  the port, and tests/alerts.jsonl is the contract. Both are exercised against
  the district's own historical posts, including the false positives
  ("Closed session: 5:30 PM", "we closed it out by having Rutgers players...").

  Why this works at all: Edison posts weather closings and delayed openings to
  the public live feed the AFTERNOON BEFORE - 14:00 to 16:30 in every case on
  record - not at 5am. A phone that checks a few times a day catches them.

  Dot-source Web.ps1 (Convert-HtmlToText) and Answer-Query.ps1 (D / DA /
  Resolve-MonthDay) before this file.
#>

Set-StrictMode -Version Latest

# Compiled patterns from the rules file, with their <parts> filled in.
$script:AlertRegex = @{}

function Get-AlertRegex {
    param([Parameter(Mandatory)] $Rules, [Parameter(Mandatory)][string] $Pattern)
    if (-not $script:AlertRegex.ContainsKey($Pattern)) {
        $parts = D (D $Rules 'alerts') 'parts'
        $p = $Pattern
        while ($true) {
            $m = [regex]::Match($p, '<([a-zA-Z]+)>')
            if (-not $m.Success) { break }
            $p = $p.Replace($m.Value, [string](D $parts $m.Groups[1].Value))
        }
        $script:AlertRegex[$Pattern] = New-Object System.Text.RegularExpressions.Regex $p
    }
    return $script:AlertRegex[$Pattern]
}

function Test-AlertText {
    param($Rules, [string] $Text, [string] $Pattern)
    if (-not $Pattern) { return $false }
    return (Get-AlertRegex $Rules $Pattern).IsMatch($Text)
}

function Edit-AlertText {
    <# Replaces every match of every pattern, then tidies the spaces. #>
    param($Rules, [string] $Text, [object[]] $Patterns, [string] $To)
    foreach ($p in $Patterns) { $Text = (Get-AlertRegex $Rules ([string]$p)).Replace($Text, $To) }
    return ([regex]::Replace($Text, '\s+', ' ')).Trim()
}

function Get-PlainAlertText {
    <# Lower case, straight quotes, single spaces: what the patterns expect. #>
    param([string] $Text)
    $t = $Text.ToLowerInvariant() -replace "[\u2018\u2019\u02bc]", "'"
    return ([regex]::Replace($t, '\s+', ' ')).Trim()
}

function Split-AlertSentences {
    <# "Jan. 26", "Mr. Lee" and "5 p.m." do not end a sentence. #>
    param([string] $Line)
    $t = [regex]::Replace($Line, '\b(mr|mrs|ms|dr|st|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|a\.m|p\.m)\.(?=\s)', '$1', 'IgnoreCase')
    return @([regex]::Split($t, '[.!?;\u2022]+(?:\s+|$)') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-DayRuns {
    <#
      Every day, or joined-up list of days, a piece of text names, in order.
      "Thursday, November 5, and Friday, November 6" is one run of two days;
      so are "January 26-27" and "Monday and Tuesday".

      Tolerates the district's real punctuation: "Monday, January, 26."
      Mirrors AlertParser.prototype.dayRuns in web/engine.js.
    #>
    param([string] $Low, [datetime] $PostedAt, $Rules)

    $posted = $PostedAt.Date
    $months = D $Rules 'months'; $weekdays = D $Rules 'weekdays'
    $alt = { param($names) (@($names) | Sort-Object { -$_.Length } | ForEach-Object { [regex]::Escape($_) }) -join '|' }
    # "sat" and "sun" are ordinary words, and there is no school then anyway.
    $wds = & $alt @($weekdays.Keys | Where-Object { $_ -ne 'sat' -and $_ -ne 'sun' })
    $mos = & $alt @($months.Keys)
    $re = New-Object System.Text.RegularExpressions.Regex (
        "\b($mos)\.?\s*,?\s+(\d{1,2})(?:st|nd|rd|th)?(?:\s*,?\s*(\d{4}))?(?![0-9])" +
        '|\b(\d{1,2})[/.\-](\d{1,2})(?:[/.\-](\d{2,4}))?(?![0-9])' +
        "|\b(?:(last|next)\s+)?($wds)\b" +
        '|\b(tomorrow|today|this morning|this afternoon|yesterday)\b')
    $tailRe = New-Object System.Text.RegularExpressions.Regex (
        "^\s*(-|\u2013|\u2014|to\b|through\b|thru\b|,?\s*and\b|&)\s*(\d{1,2})(?:st|nd|rd|th)?" +
        "(?!\d|[:/.]\d|\s*-?\s*(?:am|pm|a\.m|p\.m|hours?|hrs?|min|day|noon)\b)")

    $marks = New-Object System.Collections.ArrayList
    $pos = 0
    while ($true) {
        $m = $re.Match($Low, $pos)
        if (-not $m.Success) { break }
        $end = $m.Index + $m.Length
        $pos = $end
        $d = $null; $sort = 'date'
        if ($m.Groups[1].Success) {
            $yr = if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { 0 }
            $mo = [int](D $months $m.Groups[1].Value)
            $d = Resolve-MonthDay -Month $mo -Day ([int]$m.Groups[2].Value) -Year $yr -Today $posted
        } elseif ($m.Groups[4].Success) {
            $yr = 0
            if ($m.Groups[6].Success) { $yr = [int]$m.Groups[6].Value; if ($yr -lt 100) { $yr += 2000 } }
            $d = Resolve-MonthDay -Month ([int]$m.Groups[4].Value) -Day ([int]$m.Groups[5].Value) -Year $yr -Today $posted
            # "grades 9-12" and "from 12-1" are not dates.
            if ($d -and -not $yr -and [Math]::Abs(($d - $posted).TotalDays) -gt 14) { $d = $null }
        } elseif ($m.Groups[8].Success) {
            $sort = 'weekday'
            if ($m.Groups[7].Value -eq 'last') { $d = $posted.AddDays(-7) }
            else {
                $d = if ($m.Groups[7].Value -eq 'next') { $posted.AddDays(1) } else { $posted }
                while ([int]$d.DayOfWeek -ne [int](D $weekdays $m.Groups[8].Value)) { $d = $d.AddDays(1) }
            }
        } else {
            $sort = 'word'
            $d = switch ($m.Groups[9].Value) { 'tomorrow' { $posted.AddDays(1) } 'yesterday' { $posted.AddDays(-2) } default { $posted } }
        }
        if (-not $d) { continue }
        [void]$marks.Add(@{ At = $m.Index; End = $end; Date = $d; Sort = $sort; Span = $false })

        # "January 26-28", "January 26 and 27"
        if ($m.Groups[1].Success) {
            $t = $tailRe.Match($Low.Substring($end))
            if ($t.Success) {
                $d2 = Resolve-MonthDay -Month $mo -Day ([int]$t.Groups[2].Value) -Year $yr -Today $posted
                if ($d2 -and $d2 -gt $d) {
                    $pos = $end + $t.Length
                    [void]$marks.Add(@{ At = $end; End = $pos; Date = $d2; Sort = 'number'
                                        Span = ($t.Groups[1].Value -notmatch 'and|&') })
                }
            }
        }
    }

    $runs = New-Object System.Collections.ArrayList
    $run = $null; $prevEnd = 0
    foreach ($k in $marks) {
        $gap = if ($run) { $Low.Substring($prevEnd, $k.At - $prevEnd) } else { '' }
        $last = if ($run) { $run.Items[$run.Items.Count - 1] } else { $null }
        if ($run -and $k.Sort -eq 'number') {
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = 'date'; Span = $k.Span })
        } elseif ($run -and $k.Sort -ne $last.Sort -and $gap -match '^[\s,.():\u2013\u2014-]*$') {
            # "tomorrow, Tuesday, January 26" is one day said three ways, and
            # the written-out date is the one to go by.
            if ($k.Sort -eq 'date') { $last.Date = $k.Date; $last.Sort = 'date' }
        } elseif ($run -and $gap -match '^\s*(-|\u2013|\u2014|to|through|thru)\s*$') {
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = $k.Sort; Span = $true })
        } elseif ($run -and $gap -match '^(\s*\([^)]*\))?[\s,]*(and|or|&|/|,)\s*(on\s+)?$') {
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = $k.Sort; Span = $false })
        } else {
            $run = @{ At = $k.At; Items = (New-Object System.Collections.ArrayList) }
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = $k.Sort; Span = $false })
            [void]$runs.Add($run)
        }
        $prevEnd = $k.End
    }

    foreach ($r in $runs) {
        $days = New-Object System.Collections.ArrayList
        foreach ($it in $r.Items) {
            if ($it.Span) {
                $d = $days[$days.Count - 1].AddDays(1)
                while ($d -lt $it.Date -and $days.Count -lt 15) { [void]$days.Add($d); $d = $d.AddDays(1) }
            }
            [void]$days.Add($it.Date)
        }
        [pscustomobject]@{ At = $r.At; Days = $days.ToArray() }
    }
}

function Get-DaysNear {
    <#
      The days a closing is about: the first ones named after it, or the last
      ones before it. "January 25 - schools will be closed tomorrow" is about
      the 26th; "Thursday, October 2, all schools will be closed" has nothing
      after it. Until marks "closed through Friday", which leaves the days in
      between to be inferred, so nothing is claimed about them.
    #>
    param([string] $Before, [string] $After, [datetime] $PostedAt, $Rules)

    $b = @(Get-DayRuns $Before $PostedAt $Rules)
    $a = @(Get-DayRuns $After $PostedAt $Rules)
    $gap = if ($a.Count) { $After.Substring(0, $a[0].At) } else { '' }
    $elsewhere = $gap -match '\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|by|held|and (the|our|all))\b'
    if ($a.Count -and (-not $elsewhere -or -not $b.Count)) {
        $days = @($a[0].Days)
        if ($gap -match '\b(until|till|through|thru)( on)?\s*$') {
            $last = $days[$days.Count - 1]
            $all = New-Object System.Collections.ArrayList
            $d = $PostedAt.Date
            while ($d -le $last -and $all.Count -lt 15) { [void]$all.Add($d); $d = $d.AddDays(1) }
            return [pscustomobject]@{ Days = $all.ToArray(); Until = $true }
        }
        return [pscustomobject]@{ Days = $days; Until = $false }
    }
    $days = if ($b.Count) { @($b[$b.Count - 1].Days) } else { @() }
    return [pscustomobject]@{ Days = @($days); Until = $false }
}

function Read-AlertSentence {
    <#
      What one sentence says about whether there is school.

      Returns { Kind; Days; Undo }. Empty Days means it announces a closing
      without saying which day. The rules file explains the steps, and their
      order is the point: whatever is not a closing is taken out first, so
      what is left can be believed. Mirrors readSentence in web/engine.js.
    #>
    param([string] $Sentence, [datetime] $PostedAt, $Rules, [string] $SchoolId = '')

    $cfg = D $Rules 'alerts'
    $low = Get-PlainAlertText $Sentence
    foreach ($r in (DA $cfg 'reject')) { if ($low.Contains([string]$r)) { return } }

    $schoolWord = '\b(schools?|districts?|classes)\b'
    # Delays that can only be a school's, whatever else the sentence mentions.
    $schoolDelay = '\b(opening|start|arrival|session|dismissal|release|out|day)\b'

    $low = Edit-AlertText $Rules $low (DA $cfg 'strip') ' '
    $back = (Get-AlertRegex $Rules ([string](D $cfg 'resumes'))).Match($low)
    if ($back.Success) {
        $runs = @(Get-DayRuns $low.Substring($back.Index) $PostedAt $Rules)
        if ($runs.Count -and $low -match $schoolWord) {
            [pscustomobject]@{ Kind = 'open'; Days = @($runs[0].Days); Undo = $true }
        }
        $low = $low.Substring(0, $back.Index)
    }

    $low = Edit-AlertText $Rules $low (DA $cfg 'things') ' thing '
    $low = Edit-AlertText $Rules $low @([string](D $cfg 'thingAt')) ' thing '
    $aboutThing = $low.Contains('thing')

    # On the district's own feed, a closing that names one school or one level
    # is not everybody's, and there is no telling whose parent is reading.
    $level = (-not $SchoolId) -and (Test-AlertText $Rules $low ([string](D $cfg 'someSchools')))
    $single = (-not $SchoolId) -and ($low -notmatch '\b(schools|districts?)\b') -and
              (($level -and $low -match '\bschool\b') -or
               (Test-AlertText $Rules $Sentence ([string](D $cfg 'oneSchool'))))
    $maybe = Test-AlertText $Rules $low ([string](D $cfg 'maybe'))

    $kinds = D $cfg 'kinds'
    $hits = New-Object System.Collections.ArrayList
    $looks = @(
        @{ Kind = 'open';            Patterns = @(DA $cfg 'notClosed');          Undo = $true;  When = 'always' }
        @{ Kind = 'check';           Patterns = @(DA $cfg 'calledOff');          Undo = $true;  When = 'always' }
        @{ Kind = 'closed';          Patterns = @(DA $kinds 'closed');           Undo = $false; When = 'always' }
        @{ Kind = 'delayed_opening'; Patterns = @(DA $kinds 'delayed_opening');  Undo = $false; When = 'always' }
        @{ Kind = 'early_dismissal'; Patterns = @(DA $kinds 'early_dismissal');  Undo = $false; When = 'always' }
        @{ Kind = 'open';            Patterns = @(DA $cfg 'open');               Undo = $true;  When = 'nothing yet' }
        @{ Kind = 'check';           Patterns = @(DA $kinds 'check');            Undo = $false; When = 'nothing yet, no thing' }
    )
    foreach ($look in $looks) {
        if ($look.When -ne 'always' -and $hits.Count) { continue }
        if ($look.When -eq 'nothing yet, no thing' -and $aboutThing) { continue }
        foreach ($p in $look.Patterns) {
            foreach ($m in (Get-AlertRegex $Rules ([string]$p)).Matches($low)) {
                if (-not $m.Length) { continue }
                $at = $m.Index; $end = $at + $m.Length
                if (@($hits | Where-Object { $at -lt $_.End -and $_.At -lt $end }).Count) { continue }
                # "Bus 12 is on a two-hour delay": the delay is the bus's.
                if ($aboutThing -and $look.Kind -ne 'closed' -and $low -notmatch $schoolWord -and
                    $m.Value -notmatch $schoolDelay) { continue }
                [void]$hits.Add([pscustomobject]@{ Kind = $look.Kind; At = $at; End = $end; Text = $m.Value; Undo = $look.Undo })
            }
        }
    }

    # "Not closed, but on a two-hour delay" is a delay.
    $kept = @($hits | Where-Object { -not $_.Undo })
    if (-not $kept.Count) { $kept = @($hits) }
    $kept = @($kept | Sort-Object At)

    for ($i = 0; $i -lt $kept.Count; $i++) {
        $h = $kept[$i]
        $from = if ($i) { $kept[$i - 1].End } else { 0 }
        $next = if ($i + 1 -lt $kept.Count) { $kept[$i + 1].At } else { $low.Length }
        $near = Get-DaysNear $low.Substring($from, $h.End - $from) $low.Substring($h.End, $next - $h.End) $PostedAt $Rules
        $unsure = $maybe -or $single -or
                  ($level -and ($h.Kind -eq 'closed' -or $h.Kind -eq 'open' -or
                                (Test-AlertText $Rules $low ([string](D $cfg 'forSome')))))
        if ($h.Kind -eq 'open' -and ($unsure -or $near.Until)) { continue }
        $kind = if ($unsure -or $near.Until) { 'check' } else { $h.Kind }
        if (-not @($near.Days).Count -and $h.Kind -ne 'open' -and
            ($h.Undo -or $kind -eq 'check' -or $low.Length -gt 100 -or
             -not (Test-AlertText $Rules $h.Text ([string](D $cfg 'undated'))))) { continue }
        [pscustomobject]@{ Kind = $kind; Days = @($near.Days); Undo = $h.Undo }
    }
}

function Get-AlertsFromPost {
    <#
    .SYNOPSIS
        Extracts operational alerts from one live-feed post.
    .PARAMETER Status
        The post's `status` field - the message body, as HTML.
    .PARAMETER PostedAt
        The post's publishing time; bare dates ("Friday, September 11") are
        resolved against it.
    .PARAMETER SchoolId
        Set when the post came from one school's own feed.
    .OUTPUTS
        Zero or more @{ Kind; Date; Line; Undo } records. Kind is closed,
        delayed_opening, early_dismissal, check (may be about a closing - the
        parent reads it and decides) or open (takes a closing back).
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Status,
        [Parameter(Mandatory)][datetime] $PostedAt,
        [Parameter(Mandatory)] $Rules,
        [string] $SchoolId = ''
    )

    $cfg = D $Rules 'alerts'
    if (-not $cfg) { return @() }

    $text = Convert-HtmlToText $Status
    if (-not $text) { return @() }

    $maxLead = [int](D $cfg 'maxLeadDays')
    if (-not $maxLead) { $maxLead = 7 }
    # A weather post always refers to today or tomorrow. The lead-day window
    # keeps a "save the date" note from overriding the calendar.
    $posted = $PostedAt.Date
    $inReach = { param($d) $lead = [int]($d - $posted).TotalDays; $lead -ge -1 -and $lead -le $maxLead }

    $out = New-Object System.Collections.ArrayList
    $undated = $false; $openSaid = $false
    foreach ($rawLine in ($text -split "`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -lt 8) { continue }
        foreach ($sentence in (Split-AlertSentences $line)) {
            foreach ($r in @(Read-AlertSentence -Sentence $sentence -PostedAt $PostedAt -Rules $Rules -SchoolId $SchoolId)) {
                if (-not $r) { continue }
                if (-not @($r.Days).Count) { if ($r.Kind -eq 'open') { $openSaid = $true } else { $undated = $true } }
                foreach ($d in @($r.Days)) {
                    if (& $inReach $d) { [void]$out.Add([pscustomobject]@{ Kind = $r.Kind; Date = $d; Line = $line; Undo = $r.Undo }) }
                }
            }
        }
    }

    # "SCHOOLS CLOSED", and no day anywhere near it. Use the one other day the
    # post names, or else today and tomorrow, and leave it to the parent.
    if ($undated -and -not $out.Count) {
        $days = @($posted, $posted.AddDays(1))
        foreach ($r in @(Get-DayRuns (Get-PlainAlertText $text) $PostedAt $Rules)) {
            if (-not $r) { continue }
            if (@($r.Days | Where-Object { $_ -gt $posted -and (& $inReach $_) }).Count) { $days = @($r.Days); break }
            # "Spring Break is March 22-26. Schools will be closed that week."
            if (@($r.Days)[0] -gt $posted) { $days = @() }
        }
        $line = [regex]::Replace($text, '\s*\n\s*', ' ')
        if ($line.Length -gt 300) { $line = $line.Substring(0, 297) + '...' }
        foreach ($d in $days) { [void]$out.Add([pscustomobject]@{ Kind = 'check'; Date = $d; Line = $line; Undo = $false }) }
    }

    # "The delay for tomorrow is cancelled. Schools will open on time."
    if ($openSaid) { foreach ($a in $out) { if ($a.Kind -eq 'check' -and $a.Undo) { $a.Kind = 'open' } } }

    # One post, one verdict a day. Something definite beats "back to normal",
    # which beats "not decided" - unless nothing was taken back.
    $weigh = { param($a)
        if ($a.Kind -in @('closed', 'delayed_opening', 'early_dismissal')) { 3 }
        elseif ($a.Kind -eq 'check' -and -not $a.Undo) { 2 }
        elseif ($a.Kind -eq 'open') { 1 } else { 0 } }
    $seen = @{}
    $result = foreach ($a in $out) {
        $w = & $weigh $a
        if (@($out | Where-Object { $_.Date -eq $a.Date -and (& $weigh $_) -gt $w }).Count) { continue }
        $key = $a.Kind + $a.Date.ToString('yyyy-MM-dd')
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $a
    }
    return @($result)
}

function Merge-Alerts {
    <#
      Collapses many posts into one alert per (scope+school, kind, date),
      keeping the most recently posted wording.

      Then drops any school alert that merely repeats a district one: every
      school's feed carries the district's own closing posts verbatim, so
      without this a district snow day would show up 21 times.
    #>
    param([Parameter(Mandatory)] $Alerts)

    $byKey = @{}
    foreach ($a in @($Alerts)) {
        if ($null -eq $a) { continue }
        $sid = ''
        if ($a.PSObject.Properties['schoolId']) { $sid = [string]$a.schoolId }
        elseif ($a -is [System.Collections.IDictionary] -and $a.Contains('schoolId')) { $sid = [string]$a['schoolId'] }

        $key = ('{0}|{1}|{2}' -f $sid, $a.kind, $a.date)
        if ($byKey.ContainsKey($key)) {
            $existing = $byKey[$key]
            if ([datetime]$a.postedAt -le [datetime]$existing.postedAt) { continue }
        }
        $byKey[$key] = $a
    }

    # A later "open after all" or "the delay is cancelled" from the same feed
    # replaces what that feed said about the day before. Only the same feed: a
    # school reposting an old "schools are open" must not undo a district
    # closing. 'was' and 'wasText' remember what was replaced, so the app can
    # show the change, and so a school's copy of the old post goes with it.
    $rank = @{ 'closed' = 5; 'delayed_opening' = 4; 'early_dismissal' = 3; 'check' = 2; 'open' = 1 }
    $all = @($byKey.Values | Sort-Object { [datetime](D $_ 'postedAt') })
    foreach ($u in @($all | Where-Object { [bool](D $_ 'undo') })) {
        $uAt = [datetime](D $u 'postedAt'); $uSid = Get-AlertSchoolId $u
        $old = @($all | Where-Object {
            $_.date -eq $u.date -and [datetime](D $_ 'postedAt') -lt $uAt -and
            (Get-AlertSchoolId $_) -eq $uSid -and ($u.kind -eq 'open' -or $_.kind -ne 'closed') })
        if (-not $old.Count) { continue }
        $lost = @($old | Where-Object { $_.kind -ne 'open' } | Sort-Object { -$rank[[string]$_.kind] })
        if (-not (D $u 'was')) {
            $was     = if ($lost.Count) { [string]$lost[0].kind } else { [string](D $old[0] 'was') }
            $wasText = if ($lost.Count) { [string]$lost[0].text } else { [string](D $old[0] 'wasText') }
            if ($was) {
                if ($u -is [System.Collections.IDictionary]) { $u['was'] = $was; $u['wasText'] = $wasText }
                else { $u | Add-Member -NotePropertyMembers @{ was = $was; wasText = $wasText } -Force }
            }
        }
        $all = @($all | Where-Object { $old -notcontains $_ })
    }
    $bare = { param($t) [regex]::Replace(([string]$t).ToLowerInvariant(), '\W+', '') }
    $undone = @($all | Where-Object { -not (Get-AlertSchoolId $_) -and (D $_ 'was') })
    $all = @($all | Where-Object {
        $a = $_
        -not (Get-AlertSchoolId $a) -or -not @($undone | Where-Object {
            $_.date -eq $a.date -and (D $_ 'was') -eq $a.kind -and (& $bare (D $_ 'wasText')) -eq (& $bare $a.text) }).Count })

    # Every -f expression below is parenthesised: inside an index or a method
    # call, PowerShell splits the comma list and passes the extra operands as
    # further arguments instead of as format values.
    $districtKeys = @{}
    foreach ($a in $all) {
        $sid = Get-AlertSchoolId $a
        if (-not $sid) {
            $k = ('{0}|{1}' -f $a.kind, $a.date)
            $districtKeys[$k] = $true
        }
    }
    $kept = @($all | Where-Object {
        $sid = Get-AlertSchoolId $_
        $k = ('{0}|{1}' -f $_.kind, $_.date)
        (-not $sid) -or (-not $districtKeys.ContainsKey($k))
    })

    return @($kept | Sort-Object -Property @{Expression = { [datetime]$_.date }; Descending = $true })
}

function Get-AlertSchoolId {
    param($Alert)
    if ($null -eq $Alert) { return '' }
    if ($Alert -is [System.Collections.IDictionary]) {
        if ($Alert.Contains('schoolId')) { return [string]$Alert['schoolId'] }
        return ''
    }
    $p = $Alert.PSObject.Properties['schoolId']
    if ($p) { return [string]$p.Value }
    return ''
}

function Get-DistrictMoment {
    <#
    .SYNOPSIS
      The moment a post went up, on the clock in the district's own time zone.

    .DESCRIPTION
      "Closed tomorrow", posted at 7 PM on Monday, is about Tuesday. The
      monthly refresh runs on a GitHub machine set to UTC, where that post
      already looks like Tuesday, and "tomorrow" became Wednesday.
      Returns $null for something that is not a date.
    #>
    param([string] $Raw, [string] $TimeZone = 'America/New_York')
    [DateTimeOffset] $at = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Raw, [ref]$at)) { return $null }
    # Windows and everybody else name time zones differently.
    $windows = @{ 'America/New_York' = 'Eastern Standard Time'; 'America/Chicago' = 'Central Standard Time'
                  'America/Denver' = 'Mountain Standard Time'; 'America/Los_Angeles' = 'Pacific Standard Time' }
    $zone = $null
    foreach ($name in @($TimeZone, $windows[$TimeZone])) {
        if (-not $name -or $zone) { continue }
        try { $zone = [TimeZoneInfo]::FindSystemTimeZoneById($name) } catch { $zone = $null }
    }
    if (-not $zone) { return $at }
    return [TimeZoneInfo]::ConvertTime($at, $zone)
}

function Get-AlertsFromFeed {
    <#
      Parses a whole /live_feeds JSON response into alert records ready for the
      knowledge pack.

    .PARAMETER SchoolId
        Set when reading one school's own feed. Those alerts apply only to that
        school - a boiler failure at Lincoln is not a district closing.
        Left empty for the district feed, which applies to everyone.
    #>
    param(
        [Parameter(Mandatory)] $Feed,
        [Parameter(Mandatory)] $Rules,
        [string] $SchoolId = '',
        [datetime] $Now = (Get-Date),
        [string] $TimeZone = 'America/New_York'
    )

    $cfg = D $Rules 'alerts'
    $fresh = [int](D $cfg 'freshDays')
    if (-not $fresh) { $fresh = 14 }

    $out = New-Object System.Collections.ArrayList
    foreach ($post in (DA $Feed 'live_feeds')) {
        $status = [string](D $post 'status')
        $pubRaw = [string](D $post 'publishing_at')
        if (-not $pubRaw) { $pubRaw = [string](D $post 'formatted_date') }
        $posted = Get-DistrictMoment -Raw $pubRaw -TimeZone $TimeZone
        if ($null -eq $posted) { continue }

        foreach ($a in (Get-AlertsFromPost -Status $status -PostedAt $posted.DateTime -Rules $Rules -SchoolId $SchoolId)) {
            [void]$out.Add([ordered]@{
                # Composite, matching AlertMonitor.swift: one post can carry
                # several alerts (a single session AND a closure), and the app
                # uses this id both for SwiftUI identity and to avoid
                # notifying twice about the same thing.
                # Parenthesised: inside a hashtable literal the -f operator's
                # comma list collides with the entry separator and the file
                # will not parse.
                id       = ('{0}-{1}-{2}' -f [string](D $post 'id'), $a.Kind, $a.Date.ToString('yyyy-MM-dd'))
                kind     = $a.Kind
                date     = $a.Date.ToString('yyyy-MM-dd')
                postedAt = $posted.ToString('yyyy-MM-ddTHH:mm:ssK')
                text     = $a.Line
                author   = [string](D $post 'author_name')
                scope    = $(if ($SchoolId) { 'school' } else { 'district' })
                schoolId = $SchoolId
                undo     = [bool]$a.Undo
            })
        }
    }
    return (Merge-Alerts -Alerts $out.ToArray())
}

function Get-CleanAnnouncement {
    <#
      Strips the masthead districts paste at the top of every post.

      Edison's read "Edison Township Public Schools", then a blank line, then
      the date, then a blank line, then the actual news. Left in, every
      announcement in the app would open with the same two lines and the real
      first sentence would be pushed out of the preview.

      Mirrors cleanAnnouncement() in web/engine.js.
    #>
    param([string] $Text)

    $lines = @(($Text -split "`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    while ($lines.Count -gt 1) {
        $first = $lines[0]
        $isDate = ($first -match '^[A-Z][a-z]+ \d{1,2}, \d{4}$') -or
                  ($first -match '^\d{1,2}/\d{1,2}/\d{2,4}$')
        $isMasthead = ($first.Length -lt 60) -and
                      ($first -match '(?i)(public schools|school district|township schools)$')
        if ($isDate -or $isMasthead) { $lines = @($lines[1..($lines.Count - 1)]); continue }
        break
    }
    return (($lines -join "`n").Trim())
}

function Get-AnnouncementTitle {
    <# The first sentence, or the first line, whichever is shorter. #>
    param([string] $Body)

    $firstLine = ([string]$Body -split "`n")[0].Trim()
    $t = $firstLine
    foreach ($m in [regex]::Matches($firstLine, '[.!?](?=\s|$)')) {
        if ($m.Index -lt 15) { continue }
        if ($m.Index -gt 110) { break }
        # "Mr. Lee", "Dec. 17" and "7 p.m." do not end a sentence.
        if ($m.Value -eq '.' -and $firstLine.Substring(0, $m.Index) -match
            '(?i)\b(mr|mrs|ms|dr|st|jr|sr|vs|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|a\.m|p\.m)$') { continue }
        $t = $firstLine.Substring(0, $m.Index + 1)
        break
    }
    if ($t.Length -gt 110) { return ($t.Substring(0, 107) + '...') }
    return $t
}

function Get-AnnouncementsFromFeed {
    <#
      The rest of the feed.

      The app has always read each school's announcement feed and kept only
      the closings - about one post in twenty. The other nineteen are the
      board meeting that moved, the concert, the deadline: exactly the things
      that get forwarded around class group chats because nobody can find
      them. They were being read and dropped on the floor.

      Mirrors AlertParser.prototype.announcementsFromFeed in web/engine.js.

    .PARAMETER AlertPostIds
        Ids of posts that already produced a closing alert. Those are shown by
        the alert banner, in stronger words and with the date worked out, so
        repeating them here would be the app saying the same thing twice.
    #>
    param(
        [Parameter(Mandatory)] $Feed,
        [Parameter(Mandatory)] $Rules,
        [string] $SchoolId = '',
        [string[]] $AlertPostIds = @(),
        [datetime] $Now = (Get-Date),
        [string] $TimeZone = 'America/New_York'
    )

    $cfg = D $Rules 'alerts'
    $keepDays = [int](D $cfg 'announcementDays'); if (-not $keepDays) { $keepDays = 120 }
    $most     = [int](D $cfg 'announcementCount'); if (-not $most) { $most = 20 }
    $today = $Now.Date

    $out = New-Object System.Collections.ArrayList
    foreach ($post in (DA $Feed 'live_feeds')) {
        $pid = [string](D $post 'id')
        if ($AlertPostIds -contains $pid) { continue }

        $pubRaw = [string](D $post 'publishing_at')
        if (-not $pubRaw) { $pubRaw = [string](D $post 'formatted_date') }
        $posted = Get-DistrictMoment -Raw $pubRaw -TimeZone $TimeZone
        if ($null -eq $posted) { continue }
        $age = ($today - $posted.Date).Days
        if ($age -gt $keepDays -or $age -lt -1) { continue }

        $body = Get-CleanAnnouncement (Convert-HtmlToText ([string](D $post 'status')))
        if ($body.Length -lt 15) { continue }
        $text = if ($body.Length -gt 600) { $body.Substring(0, 597) + '...' } else { $body }

        [void]$out.Add([ordered]@{
            id       = $pid
            date     = $posted.ToString('yyyy-MM-dd')
            postedAt = $posted.ToString('yyyy-MM-ddTHH:mm:ssK')
            title    = (Get-AnnouncementTitle $body)
            text     = $text
            author   = [string](D $post 'author_name')
            schoolId = $SchoolId
        })
    }

    $sorted = @($out.ToArray() | Sort-Object -Property @{ Expression = 'date'; Descending = $true })
    if ($sorted.Count -gt $most) { $sorted = @($sorted[0..($most - 1)]) }
    return ,$sorted
}
