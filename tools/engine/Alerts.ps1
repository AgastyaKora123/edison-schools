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

# The names to look for in a post. See Set-AlertNames.
$script:AlertNames = @{ Ours = @{}; Any = $false; Schools = $null; BySchool = @{}; Levels = @{} }
$script:CommonName = '^(the|of|at|and|school|schools|district|public|township|twp|city|county|town|borough|regional|community|central|unified|independent|consolidated|area|isd|cisd|usd|cusd|sd|high|middle|elementary|primary|intermediate|junior|senior|secondary|academy|preschool|early|learning|childhood|center|campus|charter|magnet|north|south|east|west|new|day|alternative|success|online|virtual)$'

function Set-AlertNames {
    <#
      Whose posts these are: 'Ours' are the words of the district's own name,
      and 'Schools' finds one of its schools. Without it a post is read by its
      wording alone. Mirrors namesIn in web/engine.js.
    #>
    param($Pack)
    $common = $script:CommonName
    $script:AlertNames = @{ Ours = @{}; Any = $false; Schools = $null; BySchool = @{}; Levels = @{} }
    if (-not $Pack) { return }
    $words = { param($t) @([regex]::Replace((Get-PlainAlertText ([string]$t)), "[^a-z0-9\u00c0-\u024f' ]+", ' ').Split(' ') | Where-Object { $_ }) }
    $d = D $Pack 'district'
    $ours = @{}
    foreach ($w in @(& $words ('{0} {1}' -f [string](D $d 'name'), [string](D $d 'shortName')))) { $ours[$w] = $true }
    # "Township" is in our name, and in "Piscataway Township Schools".
    $mine = @{}
    foreach ($w in @($ours.Keys)) { if ($w -notmatch $common) { $mine[$w] = $true } }
    if (-not $mine.Count) { $mine = $ours }
    $found = @{}; $bySchool = @{}; $levels = @{}
    foreach ($s in (DA $Pack 'schools')) {
        $names = New-Object System.Collections.ArrayList; $bySchool[[string](D $s 'id')] = $names
        if ([string](D $s 'level') -match '^(?:elementary|middle|high)$') { $levels[[string](D $s 'id')] = [string](D $s 'level') }
        foreach ($n in (@([string](D $s 'name'), [string](D $s 'shortName')) + @(DA $s 'aliases'))) {
            $all = @(& $words $n); $full = [regex]::Replace(($all -join ' '), ' schools?$', '')
            if ($full.Length -gt 2) { [void]$names.Add($full) }
            while ($all.Count -and ($all[-1] -eq 'jr' -or $all[-1] -match $common)) { $all = @($all | Select-Object -First ($all.Count - 1)) }
            $own = @($all | Where-Object { $_ -notmatch $common -and -not $ours.ContainsKey($_) })
            $name = $all -join ' '
            if ($own.Count -and $name.Length -gt 2 -and ($all -join '') -notmatch '^\d+$') { $found[$name] = $true; [void]$names.Add($name) }
        }
    }
    $re = $null
    if ($found.Count) {
        $alt = @($found.Keys | Sort-Object @{ Expression = { $_.Length }; Descending = $true }, @{ Expression = { $_ } } | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $re = New-Object System.Text.RegularExpressions.Regex ("(?:^|[^a-z0-9'])(?:" + $alt + ")(?![a-z0-9]|'s|s'| (?:and \w+'s|jr|day|birthday|holiday|ave|avenue|street|st|road|rd|drive|lane|highway|boulevard|blvd|turnpike|pike|county|library|hospital)(?![a-z]))")
    }
    $script:AlertNames = @{ Ours = $mine; Any = ($ours.Count -gt 0); Schools = $re; BySchool = $bySchool; Levels = $levels }
}

function Test-NamesOneSchool {
    <# Whether a sentence on the district's own feed names one of its schools. #>
    param($Rules, [string] $Sentence, [string] $Low)
    if (Test-AlertText $Rules $Sentence ([string](D (D $Rules 'alerts') 'named'))) { return $true }
    if (-not $script:AlertNames.Schools) { return $false }
    return $script:AlertNames.Schools.IsMatch((Get-AlertNameText $Low))
}

function Test-NamesElse {
    <# Whether a sentence on one school's feed is about others, and not about it. #>
    param($Rules, [string] $Sentence, [string] $Low, [string] $SchoolId)
    if (-not $script:AlertNames.BySchool.ContainsKey($SchoolId)) { return $false }
    $t = " $(Get-AlertNameText $Low) "; $cfg = D $Rules 'alerts'
    foreach ($n in $script:AlertNames.BySchool[$SchoolId]) { if ($t.Contains(" $n ")) { return $false } }
    # "No school at the high school tomorrow", from an elementary school.
    $level = $script:AlertNames.Levels[$SchoolId]
    if ($level -and -not (Test-AlertText $Rules $Low ([string](D $cfg 'everyone')))) {
        $said = @([regex]::Matches($Low, '\b(elementary|middle|high)\b(?=\s+(?:schools?|students|and|or|levels?)\b)') | ForEach-Object { $_.Groups[1].Value })
        foreach ($m in [regex]::Matches($Low, '\bgrades?\s+(k|\d{1,2})\s*(?:-|\u2013|to|through)\s*(\d{1,2})\b')) {
            $from = if ($m.Groups[1].Value -eq 'k') { 0 } else { [int]$m.Groups[1].Value }; $to = [int]$m.Groups[2].Value
            if ($from -le 5) { $said += 'elementary' }
            if ($from -le 8 -and $to -ge 6) { $said += 'middle' }
            if ($to -ge 9) { $said += 'high' }
        }
        if (($said.Count -and $said -notcontains $level) -or $Low -match '\b(?:seniors|juniors|sophomores|freshmen)\b') { return $true }
    }
    # "Edison High School", in Edison: only the whole name tells.
    foreach ($list in $script:AlertNames.BySchool.Values) { foreach ($n in $list) { if ($n.Contains(' ') -and $t.Contains(" $n ")) { return $true } } }
    return ($null -ne $script:AlertNames.Schools -and $script:AlertNames.Schools.IsMatch($t)) -or
        (Test-AlertText $Rules $Sentence ([string](D $cfg 'oneSchool'))) -or (Test-AlertText $Rules $Sentence ([string](D $cfg 'named')))
}

function Get-AlertNameText {
    param([string] $Low)
    $t = [regex]::Replace([regex]::Replace($Low, '[.,;:()"]+', ' '), '\s+', ' ')
    # Not the man the holiday is for: "in honor of Dr. Martin Luther King".
    return [regex]::Replace($t, '\b(honor of|honoring|observance of|observing|memory of|birthday of|celebrat\w+|dr) (?:the )?(?:dr )?(?=\S)', '$1x')
}

function Test-NamesOtherDistrict {
    <# Whether it is about another district's schools: "Woodbridge schools are closed". #>
    param($Rules, [string] $Sentence)
    $p = [string](D (D $Rules 'alerts') 'otherDistrict')
    if (-not $script:AlertNames.Any -or -not $p) { return $false }
    foreach ($m in (Get-AlertRegex $Rules $p).Matches($Sentence)) {
        $words = @((Get-PlainAlertText $m.Groups[1].Value).Split(' '))
        if (-not @($words | Where-Object { $_ -notmatch $script:CommonName }).Count) { continue }
        if (@($words | Where-Object { $script:AlertNames.Ours.ContainsKey($_) }).Count) { continue }
        if ($script:AlertNames.Schools -and $script:AlertNames.Schools.IsMatch(($words -join ' '))) { continue }
        return $true
    }
    return $false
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
    $t = [regex]::Replace($t, '\b([ap])\.\s?m\b\.?', '$1m')
    return ([regex]::Replace($t, '\s+', ' ')).Trim()
}

# How far ahead a day school is on may be announced, and so how old a post may be.
$script:OpenLeadDays = 200

$script:ClosingHour = New-Object System.Text.RegularExpressions.Regex (
    '\bclos(?:e|es|ed|ing)\s+((?:(?:for|the|day|today|tomorrow|this|afternoon|early|on|mon(?:day)?|tues?(?:day)?|wed(?:nesday)?|thu(?:rs(?:day)?)?|fri(?:day)?|january|february|march|april|may|june|september|october|november|december|\d{1,2}(?:st|nd|rd|th)?)\b,?\s+)*)' +
    '(?:(?:beginning|starting|effective)\s+)?(?:at|by|after|as\s+of|beginning|starting)\s+(noon|\d{1,2})(?::(\d\d))?(?!\d|/|st\b|nd\b|rd\b|th\b)(?:\s*(am|pm|o''clock)\b)?')

function Test-ClosesSchool {
    <#
      Whether what "closes tomorrow at noon" is school: "All schools will", "we
      are", nothing at all. "The PTO raffle closes" and "the form will close"
      are about something else.
    #>
    param([string] $Head)
    $part = @([regex]::Split($Head, '[,:;]\s|\b(?:and|but|so|that|because)\s'))[-1]
    $words = @([regex]::Replace($part, "[^a-z' ]+", ' ').Split(' ') | Where-Object { $_ -and $_ -notmatch '^(?:will|be|is|are|was|also|now|both|all|on|to|today|tomorrow|this|next|(?:mon|tues|wednes|thurs|fri)day|(?:mon|tue|tues|wed|thu|thur|thurs|fri)|jan\w*|feb\w*|mar|march|apr\w*|may|june?|sept?\w*|oct\w*|nov\w*|dec\w*|reminder|update|early|then|please|note|st|nd|rd|th)$' })
    if (-not $words.Count -or $part -match '\b(?:schools|districts?|we|classes|students)\b') { return $true }
    if ($words[-1] -match '^(?:school|buildings?|campus(?:es)?|offices?|everyone|elementary|middle|high|preschools?|academy|isd)$') { return $true }
    return ($null -ne $script:AlertNames.Schools -and $script:AlertNames.Schools.IsMatch(' ' + (@($words | Select-Object -Last 4) -join ' ')))
}

function Convert-ClosingHours {
    <#
      "Schools will close at 1 p.m. today" is an early dismissal, and "buildings
      will be closed by 4 p.m." is after school. Neither is a day off.
    #>
    param([string] $Low)
    $Low = [regex]::Replace($Low, '\bearly\s+clos(?:ing|ure)\b(?!\s+(?:procedur|polic|plan))', 'early dismissal')
    $new = ''; $from = 0
    foreach ($m in $script:ClosingHour.Matches($Low)) {
        $words = $m.Groups[1].Value; $hour = $m.Groups[2].Value; $half = $m.Groups[4].Value
        $h = if ($hour -eq 'noon') { 12 } else { [int]$hour }
        if ($half -eq 'pm' -and $h -lt 12) { $h += 12 } elseif ($half -ne 'am' -and $h -lt 8) { $h += 12 }
        $say = $m.Value                                          # "closed as of 6 a.m."
        if ($h -ge 10 -and $h -le 23) {
            $before = $Low.Substring(0, $m.Index)
            $office = $before -match '\boffices?\b[^.;,]{0,20}$' -and $before -notmatch '\b(?:schools|classes|students|buildings)\b|\bschool\b(?!\s+offices?)'
            if (-not (Test-ClosesSchool $before) -or $h -ge 15 -or $office -or ($Low.Contains('thing') -and (Test-IsThings $Low $m.Index ($m.Index + $m.Length)))) { $say = "thing $words" }
            else {
                $say = "early dismissal ${words}at $hour"
                if ($m.Groups[3].Success) { $say += ':' + $m.Groups[3].Value }
                if ($half -in @('am', 'pm')) { $say += " $half" }
            }
        }
        $new += $Low.Substring($from, $m.Index - $from) + $say
        $from = $m.Index + $m.Length
    }
    return $new + $Low.Substring($from)
}

function Join-ClosedLines {
    <# "Edison Schools / CLOSED / Tuesday, January 12", in three lines, is one sentence. #>
    param([string] $Text)
    $t = [regex]::Replace($Text, '([^\n.!?]*[a-z][^\n.!?]*)\n\s*((?:(?:will be|are|is)\s+)?closed)(?=\W*(?:\n|\z))', '$1 $2', 'IgnoreCase')
    # "Status: CLOSED / Date: Tuesday, January 12"
    $t = [regex]::Replace($t, '\bstatus:[ \t]*([^\n:]*\b(?:clos|delay|dismiss|early|late)[^\n:]*)\n\s*date:[ \t]*', 'Schools $1 ', 'IgnoreCase')
    $t = [regex]::Replace($t, '\bdate:[ \t]*([^\n]*\d)[ \t]*\n\s*status:[ \t]*(?=[^\n]*\b(?:clos|delay|dismiss|early|late))', '$1: Schools ', 'IgnoreCase')
    # "DELAYED OPENING / Tuesday, February 2", at the top of a post.
    $t = [regex]::Replace($t, '\A(?![^\n]{0,60}\b(?:january|february|march|april|may|june|september|october|november|december)\s+\d)((?:[^\n]{0,60}\n\s*)?[^\n\d]{0,20}\b(?:delayed\s+opening|late\s+start|hour\s+delay|early\s+dismissal)[\s!:]*)\n\s*((?:(?:mon|tues|wednes|thurs|fri)day,?\s+)?(?:january|february|march|april|may|june|september|october|november|december)\s+\d{1,2}(?:,\s*\d{4})?\s*(?:\n|\z))', '$1 $2', 'IgnoreCase')
    # "February 15 was scheduled as a holiday. It will now be a school day."
    $t = [regex]::Replace($t, '\b((?:was|were|had been)\s[^\n.!?]{0,60}?\b(?:holiday|day off|break))[.!]\s+(?:it|this|(?:that|this) day)(?=\s+(?:will|is)\s[^\n.!?]{0,40}?\bschool day\b)', '$1 and', 'IgnoreCase')
    # Not in a list of dates, where the next line has news of its own.
    $lines = New-Object System.Text.RegularExpressions.Regex ('([^\n]*\bclosed)[\s:-]*\n\s*(?=(?:(?:today|tomorrow|on)\b|(?:mon|tues|wednes|thurs|fri)day\b|(?:january|february|march|april|may|june|september|october|november|december)\s+\d|\d{1,2}/\d))', 'IgnoreCase')
    $new = ''; $from = 0
    foreach ($m in $lines.Matches($t)) {
        $head = $m.Groups[1].Value
        $new += $t.Substring($from, $m.Index - $from)
        $new += $(if ($head -match '\b(?:mon|tues|wednes|thurs|fri)day\b|\b(?:jan|feb|mar|apr|may|june?|sept?|oct|nov|dec)[a-z]*\.?\s+\d|\d/\d') { $m.Value } else { "$head " })
        $from = $m.Index + $m.Length
    }
    return $new + $t.Substring($from)
}

function Test-IsThings {
    <# Whether what was found is said of a thing, and not of school. #>
    param([string] $Low, [int] $At, [int] $End)
    $after = $Low.Substring($End)
    if ($after -match '^[\s,]*(?:(?:on|for|in|with|to|of|all|any|the|our|some|no|both|at|\d+)\s+)*thing\b' -and $after -notmatch '^\s*,') { return $true }
    # The nearest part of the sentence in front of it that is more than a day or
    # a verb: "All things planned for tomorrow, January 12, are cancelled".
    $parts = @([regex]::Split($Low.Substring(0, $At), '[,:]\s|\b(?:and|but|so|because|while)\b'))
    for ($i = $parts.Count - 1; $i -ge 0; $i--) {
        $thing = $parts[$i].LastIndexOf('thing')
        if ($thing -ge 0) { return ($parts[$i].Substring($thing) -notmatch '\b(?:we|students|everyone|children)\b') }
        $words = [regex]::Replace($parts[$i], '\b(?:are|is|was|will|be|been|being|has|have|had|also|now|all|both|to|on|for|the|this|next|today|tomorrow|tonight|(?:mon|tues|wednes|thurs|fri|satur|sun)day|january|february|march|april|may|june|september|october|november|december|a|an|two|one|three)\b|[^a-z]+', '')
        if ($words) { return $false }
    }
    return $false
}

function Split-AlertSentences {
    <# "Jan. 26", "Mr. Lee" and "5 p.m." do not end a sentence. #>
    param([string] $Line)
    $t = [regex]::Replace($Line, '\b([js]r)\.(?=\s+(?:elementary|middle|high|school|day|memorial|birthday|holiday)\b)', '$1', 'IgnoreCase')
    $t = [regex]::Replace($t, '\b(mr|mrs|ms|dr|st|vs|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|hrs?|a\.m|p\.m)\.(?=\s)', '$1', 'IgnoreCase')
    $t = [regex]::Replace($t, '\b([A-Z])\.(?=\s+[A-Z][a-z])', '$1')       # "J.P. Stevens"
    # A question keeps its mark: it announces nothing.
    $t = [regex]::Replace($t, '\?+(?=\s|$)', '?.')
    return @([regex]::Split($t, '[.!;\u2022]+(?:\s+|$)') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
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
        "|\b(?:(last|next)\s+)?($wds)\b\.?" +
        '|\b(the day after tomorrow|the (?:following|next) (?:school )?day|tomorrow|today|this morning|this afternoon|yesterday)\b' +
        '|\b(rest of (?:the|this) (?:school )?week|remainder of the (?:school )?week|(?:all|entire|whole|this|this entire|this whole|next|all next|the following) (?:school )?week)\b')
    $tailRe = New-Object System.Text.RegularExpressions.Regex (
        "^\s*(-|\u2013|\u2014|to\b|through\b|thru\b|,?\s*and\b|&|,(?=\s*\d{1,2}(?:st|nd|rd|th)?\s*(?:,|and\b|&|-|\u2013|\.?$)))\s*(?:the\s+(?=\d{1,2}(?:st|nd|rd|th)))?(\d{1,2})(?:st|nd|rd|th)?" +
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
            if ($d -and -not $yr -and [Math]::Abs(($d - $posted).TotalDays) -gt 14 -and
                -not ($d -gt $posted -and $Low[$m.Index + $m.Groups[4].Length] -eq '/' -and $Low.Substring(0, $m.Index) -match '\(\s*$')) { $d = $null }
        } elseif ($m.Groups[10].Success) {
            $sort = 'week'; $d = $posted
        } elseif ($m.Groups[8].Success) {
            $sort = 'weekday'
            if ($m.Groups[7].Value -eq 'last') { $d = $posted.AddDays(-7) }
            else {
                $d = if ($m.Groups[7].Value -eq 'next') { $posted.AddDays(1) } else { $posted }
                while ([int]$d.DayOfWeek -ne [int](D $weekdays $m.Groups[8].Value)) { $d = $d.AddDays(1) }
                # "Due to Tuesday's closing", written on the Wednesday: the last one.
                if (-not $m.Groups[7].Success -and ($d - $posted).TotalDays -ge 5 -and
                    ($Low.Substring(0, $m.Index) -match '\b(?:due to|because of|after|following|since|from|given)\b[^.;,]{0,40}$' -or
                     $Low.Substring($end) -match "^'s\s+(?:\w+\s+){0,2}(?:clos|snow|delay|storm|cancel)")) { $d = $d.AddDays(-7) }
            }
        } else {
            $sort = 'word'
            $d = switch ($m.Groups[9].Value) { 'tomorrow' { $posted.AddDays(1) } 'yesterday' { $posted.AddDays(-2) } 'the day after tomorrow' { $posted.AddDays(2) } default { $posted } }
            # "Tomorrow and the following day"
            if ($m.Groups[9].Value -match '^the (following|next)') {
                $d = $(if ($marks.Count) { $marks[$marks.Count - 1].Date } else { $posted }).AddDays(1)
                while ([int]$d.DayOfWeek % 6 -eq 0) { $d = $d.AddDays(1) }
            }
        }
        if (-not $d) { continue }
        # "January 12, 2026", posted on January 11, 2027: last year's number.
        $slip = $false
        if ($sort -eq 'date' -and $yr -eq $posted.Year - 1 -and ($d - $posted).TotalDays -lt -200) {
            $close = if ($m.Groups[1].Success) { Resolve-MonthDay -Month $mo -Day ([int]$m.Groups[2].Value) -Year ($yr + 1) -Today $posted }
                     else { Resolve-MonthDay -Month ([int]$m.Groups[4].Value) -Day ([int]$m.Groups[5].Value) -Year ($yr + 1) -Today $posted }
            if ($close -and $close -ge $posted -and ($close - $posted).TotalDays -le 7) { $d = $close; $slip = $true }
        }
        # "The week of February 8"
        $monday = { param($x) $w = [int]$x.DayOfWeek; $x.AddDays(-$(if ($w -eq 0) { 6 } else { $w - 1 })) }
        $weekOf = $Low.Substring(0, $m.Index) -match '\bweek\s+of\s+(?:the\s+)?(?:[a-z]+day,?\s+)?$'
        if ($weekOf -and $sort -eq 'weekday' -and $Low.Substring($end) -match '^,?\s+(?:[a-z]+\.?\s+\d|\d)') { continue }
        if ($weekOf) { $sort = 'week'; $d = & $monday $d }
        elseif ($sort -eq 'week' -and $m.Groups[10].Value -match '\b(next|following)\b') { $d = (& $monday $d).AddDays(7) }
        [void]$marks.Add(@{ At = $m.Index; End = $end; Date = $d; Sort = $sort; Span = $false; Slip = $slip })
        if ($weekOf) { continue }

        # "January 26-28", "January 26 and 27", "January 12, 13, 14 and 15"
        if ($m.Groups[1].Success) {
            $from = $d; $stop = $end
            while ($true) {
                $t = $tailRe.Match($Low.Substring($stop))
                if (-not $t.Success) { break }
                $d2 = Resolve-MonthDay -Month $mo -Day ([int]$t.Groups[2].Value) -Year $yr -Today $posted
                if (-not $d2 -or $d2 -le $from) { break }
                $pos = $stop + $t.Length
                [void]$marks.Add(@{ At = $stop; End = $pos; Date = $d2; Sort = 'number'
                                    Span = ($t.Groups[1].Value -notmatch 'and|&|,') })
                $from = $d2; $stop = $pos
            }
        }
    }

    # Through Friday, or next week's five days when it is the weekend.
    $weekFrom = { param($x)
        $wd = [int]$x.DayOfWeek
        $d = if ($wd -eq 0) { $x.AddDays(1) } elseif ($wd -eq 6) { $x.AddDays(2) } else { $x }
        while ([int]$d.DayOfWeek -lt 6) { $d; $d = $d.AddDays(1) }
    }
    $runs = New-Object System.Collections.ArrayList
    $run = $null; $prevEnd = 0
    foreach ($k in $marks) {
        $gap = if ($run) { $Low.Substring($prevEnd, $k.At - $prevEnd) } else { '' }
        # The words between two days, without the punctuation: "Tuesday (2/2)
        # and Wednesday", "from Tuesday, February 2, through Thursday".
        $words = [regex]::Replace([regex]::Replace([regex]::Replace($gap, '\([^)]*\)', ' '), '[(),.:]', ' '), '\s+', ' ').Trim()
        # "Closed today and Wednesday's concert is moved"
        $joined = $Low.Substring($k.End) -notmatch "^'s\b" -and
                  $words -match '^((and|or|&|/|plus|as well as)( (also|again|then|possibly|maybe|likely))?|then)?( (on|for))?( the)?$'
        $last = if ($run) { $run.Items[$run.Items.Count - 1] } else { $null }
        if ($k.Sort -eq 'week') {
            # "Closed tomorrow and for the rest of the week"
            if ($run -and $joined -and $words -match '^(and|through|thru)\b') {
                $run.More = @(& $weekFrom $k.Date | Where-Object { $_ -gt $last.Date })
            } else {
                $run = $null
                [void]$runs.Add(@{ At = $k.At; Week = $true; From = $k.Date; Until = $false; More = @(); Items = (New-Object System.Collections.ArrayList) })
            }
            $prevEnd = $k.End
            continue
        }
        # "Tomorrow, Tuesday, January 26" is one day said three ways, and the
        # written-out date is the one to go by. "Tomorrow, Wednesday and
        # Thursday", said on a Monday, is three days.
        $same = $run -and $k.Sort -ne 'number' -and $k.Sort -ne $last.Sort -and $gap -match '^[\s,.():\u2013\u2014-]*$' -and
                ($k.Sort -eq 'date' -or $last.Date -eq $k.Date -or ($k.Sort -eq 'weekday' -and $last.Date.DayOfWeek -eq $k.Date.DayOfWeek))
        if ($run -and $k.Sort -eq 'number') {
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = 'date'; Span = $k.Span; Bare = $false })
        } elseif ($same) {
            if ($k.Sort -eq 'date') {
                # "Tuesday, January 13", when the 13th is a Wednesday. If a word
                # or a weekday in front of it agrees, the date is right.
                if ($last.Date -ne $k.Date -and -not ($last.Sort -eq 'weekday' -and $last.Date.DayOfWeek -eq $k.Date.DayOfWeek)) { $last['Not'] = $last.Date }
                $last['Slip'] = [bool](D $k 'Slip'); $last.Date = $k.Date; $last.Sort = 'date'
            }
        } elseif ($run -and $words -match '^(-|\u2013|\u2014|(and )?(continuing )?(to|through|thru)( and including)?)( on)?$') {
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = $k.Sort; Span = $true; Bare = $false })
        } elseif ($run -and $words -match '^(until|till)( on)?$') {
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = $k.Sort; Span = $true; Bare = $false })
            $run.Until = $true
        } elseif ($run -and $joined -and ($words -or $gap -match '[,)]' -or $k.Sort -eq $last.Sort)) {
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = $k.Sort; Span = $false; Bare = (-not $words) })
        } else {
            $run = @{ At = $k.At; Week = $false; Until = $false; More = @(); Items = (New-Object System.Collections.ArrayList) }
            [void]$run.Items.Add(@{ Date = $k.Date; Sort = $k.Sort; Span = $false; Bare = $false; Slip = [bool](D $k 'Slip') })
            [void]$runs.Add($run)
        }
        $prevEnd = $k.End
    }

    foreach ($r in $runs) {
        if ($r.Week) {
            [pscustomobject]@{ At = $r.At; Days = @(& $weekFrom $r.From); More = @(); Week = $true; Until = $false; Weekday = $false }
            continue
        }
        $days = New-Object System.Collections.ArrayList
        foreach ($it in $r.Items) {
            # "Closed Thursday and Friday", posted on a Friday: the next one.
            if ($it.Sort -eq 'weekday' -and $days.Count) {
                while ($it.Date -le $days[$days.Count - 1]) { $it.Date = $it.Date.AddDays(7) }
            }
            if ($it.Span) {
                $d = $days[$days.Count - 1].AddDays(1)
                while ($d -lt $it.Date -and $days.Count -lt 15) { [void]$days.Add($d); $d = $d.AddDays(1) }
            }
            [void]$days.Add($it.Date)
        }
        # Two answers to "which day": both of them, and neither for certain.
        $wrong = @($r.Items | Where-Object { (D $_ 'Not') }); $slips = @($r.Items | Where-Object { (D $_ 'Slip') }).Count -gt 0
        if ($wrong.Count -and $days.Count -eq 1 -and [Math]::Abs(($wrong[0].Not - $days[0]).TotalDays) -le 14) {
            if ($wrong[0].Not -lt $days[0]) { $days.Insert(0, $wrong[0].Not) } else { [void]$days.Add($wrong[0].Not) }
        }
        # "February 2, Wednesday": one of the two is wrong, if it is one day.
        $odd = $r.Items.Count -eq 2 -and $r.Items[1].Bare -and $r.Items[1].Sort -ne $r.Items[0].Sort -and $r.Items[1].Sort -ne 'date'
        [pscustomobject]@{ At = $r.At; Days = $days.ToArray(); More = @($r.More); Week = $false; Until = ([bool]$r.Until -or $odd -or $wrong.Count -gt 0 -or $slips)
                           Weekday = ($r.Items.Count -eq 1 -and $r.Items[0].Sort -eq 'weekday' -and $r.Items[0].Date -eq $posted) }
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

    $near = Get-NearestDays $Before $After $PostedAt $Rules
    # "For two days beginning tomorrow"
    $both = $Before + ' ' + $After
    $n = [regex]::Match($both, '\bfor\s+(?:the\s+next\s+)?(two|three|four|five|[2-5])\s+(?:school\s+)?days\b')
    if ($n.Success -and -not $near.Week -and @($near.Days).Count -lt 2) {
        $sure = @($near.Days).Count -and -not $near.Until -and $both -match '\b(?:beginning|starting|start(?:s|ing)?)\b'
        $w = $n.Groups[1].Value
        $many = switch ($w) { 'two' { 2 } 'three' { 3 } 'four' { 4 } 'five' { 5 } default { [int]$w } }
        if (-not @($near.Days).Count) { $many++ }
        $days = New-Object System.Collections.ArrayList
        [void]$days.Add($(if (@($near.Days).Count) { @($near.Days)[0] } else { $PostedAt.Date }))
        $d = $days[0].AddDays(1)
        while ($days.Count -lt $many) {
            if ([int]$d.DayOfWeek -gt 0 -and [int]$d.DayOfWeek -lt 6) { [void]$days.Add($d) }
            $d = $d.AddDays(1)
        }
        return [pscustomobject]@{ Days = $days.ToArray(); Until = (-not $sure); Week = $false; Weekday = $false }
    }
    return $near
}

function Get-NearestDays {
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
            # "Winter Recess begins December 24, and schools will be closed
            # through January 1": from the 24th, not from today.
            $d = $PostedAt.Date
            if ($b.Count) { $start = @($b[$b.Count - 1].Days)[0]; if ($start -gt $d -and $start -lt $last) { $d = $start } }
            while ($d -le $last -and $all.Count -lt 15) { [void]$all.Add($d); $d = $d.AddDays(1) }
            return [pscustomobject]@{ Days = $all.ToArray(); Until = $true; Week = $false; Weekday = $false }
        }
        return [pscustomobject]@{ Days = $days; Until = ($a[0].Week -or $a[0].Until); Week = $a[0].Week; Weekday = $a[0].Weekday }
    }
    if ($b.Count) {
        $r = $b[$b.Count - 1]
        return [pscustomobject]@{ Days = @($r.Days); Until = ($r.Week -or $r.Until); Week = $r.Week; Weekday = $r.Weekday }
    }
    return [pscustomobject]@{ Days = @(); Until = $false; Week = $false; Weekday = $false }
}

function Read-AlertSentence {
    <#
      What one sentence says about whether there is school.

      Returns { Kind; Days; Undo; About; Ongoing }. Empty Days means it announces a closing
      without saying which day. The rules file explains the steps, and their
      order is the point: whatever is not a closing is taken out first, so
      what is left can be believed. Mirrors readSentence in web/engine.js.
    #>
    param([string] $Sentence, [datetime] $PostedAt, $Rules, [string] $SchoolId = '')

    $cfg = D $Rules 'alerts'
    $low = Get-PlainAlertText $Sentence
    if ($low.EndsWith('?')) { return }            # "Will school be closed tomorrow?"
    foreach ($r in (DA $cfg 'reject')) { if ($low.Contains([string]$r)) { return } }

    $schoolWord = '\b(schools?|districts?|classes)\b'
    # Delays that can only be a school's, whatever else the sentence mentions.
    $schoolDelay = '\b(opening|start|arrival|session|dismissal|release|out|day)\b'

    $low = Edit-AlertText $Rules $low (DA $cfg 'strip') ' '
    $asked = Get-PlainAlertText $Sentence

    # "The concert will be on Thursday, February 11 due to the recent closing"
    if (D $cfg 'reason') {
        $new = ''; $from = 0
        foreach ($m in (Get-AlertRegex $Rules ([string](D $cfg 'reason'))).Matches($low)) {
            $end = $m.Index + $m.Length
            $runs = @(@(Get-DayRuns $m.Value $PostedAt $Rules) + @(Get-DayRuns $low.Substring($end, [Math]::Min(12, $low.Length - $end)) $PostedAt $Rules | Where-Object { $_ -and $_.At -lt 2 }) | Where-Object { $_ })
            $tomorrows = $m.Value -match "\btomorrow's\b"
            $soon = if ($runs.Count -or $tomorrows) { $tomorrows -or @($runs | ForEach-Object { $_.Days } | Where-Object { $_ -ge $PostedAt.Date }).Count -gt 0 }
                    else { $low -match '\b(?:today|tomorrow|tonight|this (?:morning|afternoon|evening))\b' -and
                           -not @(Get-DayRuns $low $PostedAt $Rules | Where-Object { $_ } | ForEach-Object { $_.Days } | Where-Object { ($_ - $PostedAt.Date).TotalDays -gt 1 }).Count }
            $new += $low.Substring($from, $m.Index - $from) + $(if ($soon) { $m.Value } else { ' ' })
            $from = $end
        }
        $low = [regex]::Replace($new + $low.Substring($from), '\s+', ' ').Trim()
    }

    # "Closed Wednesday, January 13, not tomorrow": tomorrow is taken back.
    $not = if (D $cfg 'notDay') { (Get-AlertRegex $Rules ([string](D $cfg 'notDay'))).Match($low) } else { $null }
    $saidNot = $false
    if ($not -and $not.Success -and ($low -match $schoolWord -or $low -match '\bwe\b')) {
        $rest = $low.Substring($not.Index + $not.Length)
        $run = @(Get-DayRuns $rest $PostedAt $Rules)
        if ($run.Count -and $run[0].At -eq 0 -and -not $run[0].Week) {
            $saidNot = $true
            [pscustomobject]@{ Kind = 'check'; Days = @(@($run[0].Days)[0]); Undo = $true; About = ''; Ongoing = $false }
            $low = $low.Substring(0, $not.Index) + ([regex]'^(?:\w+day|\w+)\b(?:,?\s+[a-z]+\s+\d{1,2})?').Replace($rest, ' ', 1)
        }
    }

    # "We will use Presidents Day, February 15, as a make-up day."
    $made = if (D $cfg 'makeUp') { (Get-AlertRegex $Rules ([string](D $cfg 'makeUp'))).Match($asked) } else { $null }
    if ($made -and $made.Success) {
        # "Due to today's closing, March 29 will now be a school day": the day it
        # is said of, and not the one that is the reason. "Schools will be closed
        # on February 2, and March 29 will now be a school day" is two pieces of
        # news.
        $from = 0
        if (D $cfg 'leadIn') { $lead = (Get-AlertRegex $Rules ([string](D $cfg 'leadIn'))).Match($asked); if ($lead.Success -and $lead.Length -le $made.Index) { $from = $lead.Length } }
        $head = $asked.Substring($from, $made.Index - $from)
        $shut = [regex]::Match($head, '\b(?:clos(?:ed|ing|e)|no school)\b'); $join = $head.LastIndexOf(' and ')
        if ($shut.Success -and $join -gt $shut.Index) {
            Read-AlertSentence -Sentence $head.Substring(0, $join) -PostedAt $PostedAt -Rules $Rules -SchoolId $SchoolId
            $from += $join + 5
        }
        $runs = @(Get-DayRuns $asked.Substring($from) $PostedAt $Rules); $end = $made.Index + $made.Length - $from
        if ($runs.Count) {
            $run = @($runs | Where-Object { $_.At -lt $end } | Select-Object -Last 1)
            if (-not $run.Count) { $run = @($runs[0]) }
            return [pscustomobject]@{ Kind = 'open'; Days = @($run[0].Days); Undo = $true; About = ''; Ongoing = $false; Extra = $true }
        }
    }
    # "The make-up day for this closure will be Monday, March 29."
    $on = [string](D $cfg 'makeUpOn')
    if ($on -and -not (Test-AlertText $Rules $asked ([string](D $cfg 'maybe')))) {
        $m = (Get-AlertRegex $Rules $on).Match($asked)
        if ($m.Success) {
            $run = @(Get-DayRuns $asked.Substring($m.Index + $m.Length) $PostedAt $Rules)
            if ($run.Count -and -not $run[0].Week) {
                [pscustomobject]@{ Kind = 'open'; Days = @($run[0].Days); Undo = $true; About = ''; Ongoing = $false; Extra = $true }
            }
            $cut = (Get-AlertRegex $Rules $on).Match($low)
            if ($cut.Success) { $low = $low.Substring(0, $cut.Index) }
        }
    }

    $reopens = $null
    $back = (Get-AlertRegex $Rules ([string](D $cfg 'resumes'))).Match($low)
    if ($back.Success) {
        $runs = @(Get-DayRuns $low.Substring($back.Index) $PostedAt $Rules)
        if ($runs.Count -and $low.Substring(0, $back.Index) -notmatch '\boffices?\b[^.;]{0,12}$' -and
            ($low -match $schoolWord -or ($low -match '\bwe\b' -and -not (Edit-AlertText $Rules $low (DA $cfg 'things') ' thing ').Contains('thing')))) {
            $reopens = @($runs[0].Days)[0]
            $again = -not (Edit-AlertText $Rules $low (DA $cfg 'things') ' thing ').Contains('thing') -and ($SchoolId -or
                -not ((Test-AlertText $Rules $asked ([string](D $cfg 'someSchools'))) -or (Test-NamesOneSchool $Rules $Sentence $asked) -or (Test-NamesOtherDistrict $Rules $Sentence)))
            [pscustomobject]@{ Kind = 'open'; Days = @($runs[0].Days); Undo = $true; About = ''; Ongoing = $false; Again = $again }
        }
        $low = $low.Substring(0, $back.Index)
    }

    $low = Edit-AlertText $Rules $low (DA $cfg 'things') ' thing '
    $low = Convert-ClosingHours (Edit-AlertText $Rules $low @([string](D $cfg 'thingAt')) ' thing ')
    $aboutThing = $low.Contains('thing')
    # "The game cancelled because of the school closing will be played
    # Wednesday": the day is the game's.
    if ($aboutThing -and (Test-AlertText $Rules $low ([string](D $cfg 'moved')))) { return }

    # On the district's own feed, a closing that names one school or one level
    # is not everybody's, and there is no telling whose parent is reading.
    $some = [string](D $cfg 'someSchools')
    $level = (-not $SchoolId) -and ((Test-AlertText $Rules $low $some) -or (Test-AlertText $Rules $asked $some))
    $everyone = Test-AlertText $Rules $low ([string](D $cfg 'everyone'))
    $single = if ($SchoolId) { Test-NamesElse $Rules $Sentence $asked $SchoolId } else { ((($low -notmatch '\b(schools|districts?)\b') -and
              (($level -and $low -match '\bschool\b') -or
               (Test-AlertText $Rules $Sentence ([string](D $cfg 'oneSchool'))))) -or
              (-not $everyone -and (Test-NamesOneSchool $Rules $Sentence $asked))) }
    $maybe = (Test-AlertText $Rules $low ([string](D $cfg 'maybe'))) -or $asked -match '\bin the event (?:of|that)\b' -or
             ((-not $SchoolId) -and (Test-NamesOtherDistrict $Rules $Sentence))

    $kinds = D $cfg 'kinds'
    $hits = New-Object System.Collections.ArrayList
    $looks = @(
        @{ Kind = 'open';            Patterns = @(DA $cfg 'notClosed');          Undo = $true;  When = 'always' }
        @{ Kind = 'check';           Patterns = @(DA $cfg 'calledOff');          Undo = $true;  When = 'always' }
        @{ Kind = 'closed';          Patterns = @(DA $kinds 'closed');           Undo = $false; When = 'always' }
        @{ Kind = 'delayed_opening'; Patterns = @(DA $kinds 'delayed_opening');  Undo = $false; When = 'always' }
        @{ Kind = 'early_dismissal'; Patterns = @(DA $kinds 'early_dismissal');  Undo = $false; When = 'always' }
        @{ Kind = 'closed';          Patterns = @([string](D $cfg 'alsoClosed')); Undo = $false; When = 'something, and not closed' }
        @{ Kind = 'open';            Patterns = @(DA $cfg 'open');               Undo = $true;  When = 'nothing yet, or closed' }
        @{ Kind = 'closed';          Patterns = @([string](D $cfg 'alsoClosed')); Undo = $false; When = 'only open' }
        @{ Kind = 'check';           Patterns = @(DA $kinds 'check');            Undo = $false; When = 'nothing yet' }
    )
    $before = 0; $mixed = $false; $lookedOpen = $false
    foreach ($look in $looks) {
        if ($look.When -eq 'nothing yet, or closed') {
            # "Open tomorrow and closed Wednesday". When both are said of one
            # day, or no telling of which, neither is to be believed.
            $mixed = @($hits | Where-Object { $_.Kind -eq 'closed' -and -not $_.Undo }).Count -gt 0
            if (-not $mixed -and $hits.Count) { continue }
            $before = $hits.Count; $lookedOpen = $true
        } elseif ($look.When -eq 'only open') {
            if (-not $lookedOpen) { continue }
            # "School will be in session virtually tomorrow"
            if (-not $mixed -and $hits.Count -and (Test-AlertText $Rules $low ([string](D $cfg 'remoteWord')))) {
                foreach ($h in $hits) { $h.Kind = 'check'; $h.Undo = $false }
            }
            if ($mixed -or -not $hits.Count -or -not $look.Patterns[0]) { continue }
        } elseif ($look.When -eq 'something, and not closed') {
            # "Early dismissal today and closed tomorrow"
            if (-not $look.Patterns[0] -or -not @($hits | Where-Object { -not $_.Undo }).Count -or
                @($hits | Where-Object { $_.Kind -eq 'closed' }).Count) { continue }
        } elseif ($look.When -ne 'always' -and $hits.Count) { continue }
        foreach ($p in $look.Patterns) {
            foreach ($m in (Get-AlertRegex $Rules ([string]$p)).Matches($low)) {
                if (-not $m.Length) { continue }
                $at = $m.Index; $end = $at + $m.Length
                if (@($hits | Where-Object { $at -lt $_.End -and $_.At -lt $end }).Count) { continue }
                # "Bus 12 is on a two-hour delay": the delay is the bus's. "We
                # will be on a two-hour delay so that the lots can be cleared"
                # is not.
                if ($aboutThing -and $look.Kind -ne 'closed' -and $low -notmatch $schoolWord -and $m.Value -notmatch '\bstudents\b' -and
                    ($look.Kind -eq 'check' -or $m.Value -notmatch $schoolDelay) -and (Test-IsThings $low $at $end)) { continue }
                if ($look.Kind -eq 'check' -and -not $look.Undo) {
                    # "The high school guidance office will be closed Friday"
                    $upTo = $low.Substring(0, $end)
                    if ($upTo -match '\bthing\s+(?:(?:will|is|are|be|also|now|remain)\s+)*clos(?:ed|ing)$' -and
                        $upTo -notmatch '\b(?:schools|classes|districts?(?!'')|buildings|and|all)\b') { continue }
                    # "The game scheduled for tomorrow has been cancelled",
                    # "Coffee with the Principal is cancelled".
                    if ($m.Value -match '^(?:cancel+ed|called\s+off)$' -and
                        $low -notmatch '\b(?:schools|classes|students|districts?|buildings|sessions?|everything|all|school\s+day)\b' -and
                        ($low -notmatch $schoolWord -or $low.Substring(0, $at) -match '\bthing\b')) { continue }
                }
                # "Open from 11 to 1 for meal pickup" is not school.
                if ($look.Kind -eq 'open' -and $look.When -eq 'nothing yet, or closed' -and
                    (Test-AlertText $Rules $low.Substring($end) ([string](D $cfg 'openFor')))) { continue }
                # "Tomorrow is a virtual day, not a snow day": not a normal one.
                $said = if ($look.Undo -and $look.When -eq 'always' -and $look.Kind -eq 'open' -and $low -match '^(?!.*\bnot\s+(?:be\s+)?(?:an?\s+)?(?:virtual|remote)\b).*\b(?:virtual|remote|e-?learning|online|cyber|asynchronous)\b[^.;]{0,25}?\bday\b') { 'check' } else { $look.Kind }
                [void]$hits.Add([pscustomobject]@{ Kind = $said; At = $at; End = $end; Text = $m.Value; Undo = $look.Undo })
            }
        }
    }

    $opens = @(for ($i = $before; $i -lt $hits.Count; $i++) { if ($hits[$i].Kind -eq 'open') { $hits[$i] } })
    $mixed = $lookedOpen -and $opens.Count -gt 0 -and @($hits | Where-Object { $_.Kind -eq 'closed' -and -not $_.Undo }).Count -gt 0

    # "The delay has been turned into an all-remote day": a delay and a closing
    # in one breath, and no telling which of them stands.
    $torn = $false
    if (-not @($hits | Where-Object { $_.Kind -eq 'closed' }).Count -and
        @($hits | Where-Object { $_.Kind -in @('delayed_opening', 'early_dismissal') }).Count) {
        $left = $low
        foreach ($h in $hits) { $i = $left.IndexOf($h.Text); if ($i -ge 0) { $left = $left.Remove($i, $h.Text.Length).Insert($i, ' ') } }
        $left = [regex]::Replace($left, '\bthing\b[^.;,]*|\bnot\b[^.;,]{0,12}\bclos\w+', ' ')
        $torn = Test-AlertText $Rules $left ([string](D $cfg 'closingWord'))
    }

    # "Not closed, but on a two-hour delay" is a delay.
    $kept = @($hits | Where-Object { $mixed -or -not $_.Undo })
    if (-not $kept.Count) { $kept = @($hits) }
    $kept = @($kept | Sort-Object At)
    $both = $false
    if ($mixed) {
        $on = @(); $off = @()
        for ($i = 0; $i -lt $kept.Count; $i++) {
            $from = if ($i) { $kept[$i - 1].End } else { 0 }
            $next = if ($i + 1 -lt $kept.Count) { $kept[$i + 1].At } else { $low.Length }
            $near = Get-DaysNear $low.Substring($from, $kept[$i].End - $from) $low.Substring($kept[$i].End, $next - $kept[$i].End) $PostedAt $Rules
            $days = @($near.Days)
            if ($kept[$i].Kind -eq 'open') { if (-not $days.Count) { $both = $true }; $on += $days }
            elseif ($kept[$i].Kind -eq 'closed') { $off += $days }
        }
        if (@($on | Where-Object { $off -contains $_ }).Count) { $both = $true }
        if ($both) {
            $kept = @($kept | Where-Object { $_.Kind -ne 'open' })
            foreach ($h in $kept) { if ($h.Kind -eq 'closed') { $h.Kind = 'check' } }
        }
    }

    $used = @{}
    for ($i = 0; $i -lt $kept.Count; $i++) {
        $h = $kept[$i]
        $from = if ($i) { $kept[$i - 1].End } else { 0 }
        $next = if ($i + 1 -lt $kept.Count) { $kept[$i + 1].At } else { $low.Length }
        # "Wednesday is an early dismissal and Thursday is a single session"
        $front = $low.Substring($from, $h.End - $from); $after = $low.Substring($h.End, $next - $h.End)
        if ($i + 1 -lt $kept.Count -and $after -match '^,?\s*and\b' -and @(Get-DayRuns $front $PostedAt $Rules).Count -and
            @(Get-DayRuns ([regex]::Replace($after, '^,?\s*and\s+(?:on\s+)?', '')) $PostedAt $Rules | Where-Object { $_.At -eq 0 }).Count) { $after = '' }
        $near = Get-DaysNear $front $after $PostedAt $Rules
        foreach ($d in @($near.Days)) { $used[$d.ToString('yyyy-MM-dd')] = $true }
        $part = $level -and -not $everyone
        $unsure = $maybe -or $single -or $part -or $torn
        # "Schools are open tomorrow, except Lincoln": somebody's is not.
        $but = $h.Kind -eq 'open' -and $low -match '\b(?:except(?:ion)?|other than)\b'
        if ($h.Kind -eq 'open' -and -not $but -and ($unsure -or $near.Until)) { continue }
        if ($h.Undo -and $near.Week) { continue }
        $kind = if ($unsure -or $near.Until) { 'check' } else { $h.Kind }
        $days = @($near.Days)
        # "Closed until further notice"
        if (-not $h.Undo -and $h.Kind -in @('closed', 'check') -and -not $aboutThing -and
            (Test-AlertText $Rules $low ([string](D $cfg 'untilNotice'))) -and $h.Text -match '\b(clos\w+|cancel\w*|no (school|classes))\b') {
            $more = @()
            $d = if ($days.Count) { $days[-1].AddDays(1) } else { $PostedAt.Date }
            for (; ($d - $PostedAt.Date).TotalDays -le 14; $d = $d.AddDays(1)) { if ([int]$d.DayOfWeek % 6) { $more += $d } }
            [pscustomobject]@{ Kind = 'check'; Days = $more; Undo = $false; About = ''; Ongoing = $true }
            foreach ($d in $more) { $used[$d.ToString('yyyy-MM-dd')] = $true }
            if (-not $days.Count) { continue }
        }
        # "Closed Tuesday and will reopen Thursday": Wednesday too.
        if ($h.Kind -eq 'closed' -and $reopens -and $days.Count) {
            for ($d = $days[-1].AddDays(1); $d -lt $reopens -and $days.Count -lt 15; $d = $d.AddDays(1)) { $days += $d }
        }
        if ($near.Weekday -and $kind -ne 'open') {
            # "Closed Monday", posted on a Monday.
            if (Test-AlertText $Rules $low ([string](D $cfg 'nextDay'))) { $days = @($days[0].AddDays(7)) }
            elseif (-not (Test-AlertText $Rules $low ([string](D $cfg 'thisDay')))) { $kind = 'check'; $days = @($days[0], $days[0].AddDays(7)) }
        }
        # "12-month employees report on a two-hour delay."
        if (-not $days.Count -and $h.Kind -in @('delayed_opening', 'early_dismissal') -and $low -notmatch $schoolWord -and $low -notmatch '\bstudents\b' -and
            $low -match '\b(staff|employees|personnel|custod\w+|administrators?|offices?)\b') { continue }
        # "On delayed opening days, high schools open at 9:40."
        if (-not $days.Count -and $low -match '^\W*(?:please\s+note\W+|reminder\W+)?on\s+(?:(?:any|all|a|the)\s+)?(?:[\w-]+\s+){0,2}?(?:delay\w*|late|early|half|single|snow)\b[^.;,]{0,25}?\bdays?\b') { continue }
        # "In the event of a two-hour delay, elementary schools begin at 10:55."
        if (-not $days.Count -and $maybe -and $low -match '^(?:[^:]{0,40}:\s*|(?:just\s+)?(?:an?\s+)?(?:\w+\s+)?reminder(?:\s+that)?\s+|please\s+(?:note|remember)\s+(?:that\s+)?)?(?:if|in the (?:event|thing)|in case|when|whenever|should)\b') { continue }
        # What an earlier post was about, going by the words that take it back.
        $of = if ($h.Text -match 'dismiss|releas|session|half|early') { 'early_dismissal' } elseif ($h.Text -match 'delay|late') { 'delayed_opening' } elseif ($h.Text -match 'clos|cancel') { 'closed' } else { '' }
        # "The two-hour delay has been cancelled", and no day in it.
        if (-not $days.Count -and $h.Undo -and $h.Kind -eq 'check') {
            [pscustomobject]@{ Kind = 'check'; Days = @(); Undo = $true; About = $of; Ongoing = $false; Like = ''; Back = $true }
            continue
        }
        if (-not $days.Count -and $h.Kind -ne 'open' -and -not $both) {
            if ($h.Undo -or $low.Length -gt $(if ($h.Kind -eq 'closed') { 220 } else { 160 })) { continue }
            if ($h.Kind -eq 'check') { if ($unsure -or -not (Test-AlertText $Rules $low ([string](D $cfg 'undatedCheck')))) { continue } }
            elseif (($kind -eq 'check' -and -not $part -and -not $single) -or
                    -not ((Test-AlertText $Rules $h.Text ([string](D $cfg 'undated'))) -or (Test-AlertText $Rules $low ([string](D $cfg 'undatedIf'))))) { continue }
        }
        # What it would have been, if it were about everybody.
        $about = if ($part -and -not $maybe -and -not $single -and -not $torn -and $kind -eq 'check' -and -not $h.Undo -and $h.Kind -ne 'check') { $h.Kind } else { '' }
        # "The two-hour delay has been cancelled and schools will open on time
        # today."
        if ($kind -eq 'check' -and $h.Kind -eq 'check' -and $h.Undo -and -not $but -and -not $unsure -and $of -and $h.Text -notmatch 'moved|changed|postponed|rescheduled' -and
            @(DA $cfg 'open' | Where-Object { Test-AlertText $Rules $low.Substring($h.End) ([string]$_) }).Count) { $kind = 'open'; $about = $of }
        # "Schools will dismiss at their regular times today" takes back an
        # early dismissal, and not this morning's delay.
        if ($kind -eq 'open' -and $h.Text -match '\b(?:dismiss|releas|let\s+out|end)') { $about = 'early_dismissal' }
        elseif ($kind -eq 'open' -and $h.Text -match '\b(?:on\s+time|on-time|no\s+delay|(?:opening|start|arrival)$)') { $about = 'delayed_opening' }
        [pscustomobject]@{ Kind = $kind; Days = $days; Undo = ($h.Undo -and -not $but); About = $about; Ongoing = $false; Like = $h.Kind }
    }

    # "The single session on February 11 has been moved to February 25": neither
    # day is what the calendar says.
    if (@($kept | Where-Object { $_.Undo -and $_.Kind -eq 'check' -and $_.Text -match '\b(?:rescheduled|postponed|moved|changed)\b' }).Count) {
        $other = @(Get-DayRuns $low $PostedAt $Rules | Where-Object { $_ -and -not $_.Week } | ForEach-Object { $_.Days } |
            Where-Object { $_ -ge $PostedAt.Date -and -not $used.ContainsKey($_.ToString('yyyy-MM-dd')) })
        if ($other.Count) { [pscustomobject]@{ Kind = 'check'; Days = $other; Undo = $true; About = ''; Ongoing = $false } }
    }

    # Words of a closing or a day off, a day, and nothing here that could read
    # the two together: a parent should see it, and not "open".
    if (-not $hits.Count -and -not $saidNot -and $low.Length -le 300) {
        $m = (Get-AlertRegex $Rules ([string](D $cfg 'hint'))).Match($low)
        if ($m.Success) {
            $end = $m.Index + $m.Length
            $on = @((Get-DaysNear $low.Substring(0, $end) $low.Substring($end) $PostedAt $Rules).Days | Where-Object { $_ -ge $PostedAt.Date -and $_ -le $PostedAt.Date.AddDays(21) })
            # "All classes and activities are suspended", "classes will not meet"
            $plainly = $m.Value -match '^(?:schools?|classes)\b.*\b(?:suspended|not\s+(?:thing|operate))$'
            if ($on.Count -and ($plainly -or (-not ($aboutThing -and $m.Value -notmatch '\bstudents\b' -and (Test-IsThings $low $m.Index $end)) -and
                $m.Value -notmatch '\bthing\b')) -and -not (Test-AlertText $Rules $low ([string](D $cfg 'openFor')))) {
                [pscustomobject]@{ Kind = 'check'; Days = $on; Undo = $false; About = ''; Ongoing = $false; Net = $true }
            }
        }
    }

    # A day named in the same breath as a closing, and joined to it in some way
    # this did not follow. Not one to call open.
    $first = @($kept | Where-Object { $_.Kind -eq 'closed' -and -not $_.Undo })
    if ($first.Count) {
        $from = $first[0].End; $rest = @()
        foreach ($run in @(Get-DayRuns $low $PostedAt $Rules)) {
            if (-not $run -or $run.At -lt $from) { continue }
            $gap = $low.Substring($from, $run.At - $from)
            $from = $run.At
            if ($low.Substring($run.At) -match "^[a-z]+('s| (night|evening))\b" -or
                $gap -match '\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|held|until|deadline|original\w*|announc\w+|meet\w*)\b') { continue }
            foreach ($d in (@($run.Days) + @($run.More))) {
                if ($d -and $d -gt $PostedAt.Date -and [int]$d.DayOfWeek % 6 -and -not $used.ContainsKey($d.ToString('yyyy-MM-dd'))) { $rest += $d }
            }
        }
        if ($rest.Count) { [pscustomobject]@{ Kind = 'check'; Days = $rest; Undo = $false; About = ''; Ongoing = $false } }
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

    $text = Join-ClosedLines (Convert-HtmlToText $Status)
    if (-not $text) { return @() }
    # "After-school enrichment runs Tuesdays. There will be no classes on January
    # 19": the program's. Only what comes after it: "No classes tomorrow. Clubs
    # are cancelled too" is school.
    $flat = Get-PlainAlertText $text
    $course = if (D $cfg 'program') { (Get-AlertRegex $Rules ([string](D $cfg 'program'))).Match($flat) } else { $null }
    if ($course -and $course.Success -and [regex]::Replace($flat, '\bafter-? ?schools?\b', ' ') -notmatch '\b(?:schools|districts?|snow|weather|emergency)\b|\bschool (?:is|will be) closed\b') {
        $first = [regex]::Match($text, '\bno class(?:es)?\b|\bclass(?:es)?\b[^.;]{0,40}?\b(?:cancel|not )', 'IgnoreCase')
        if ($first.Success -and $first.Index -gt $course.Index) {
            $text = [regex]::Replace([regex]::Replace($text, '\bno class(?:es)?\b', 'no sessions', 'IgnoreCase'), '\bclass(?:es)?(?= (?:\w+ ){0,3}(?:cancel|not |resum))', 'sessions', 'IgnoreCase')
        }
    }
    # A sheet of times for every kind of day.
    $flat = Get-PlainAlertText $text
    $sheet = (Test-AlertText $Rules $flat ([string](D $cfg 'sheet'))) -and
             $flat -notmatch '\b(?:today|tomorrow|tonight|this morning|in effect|will (?:be )?(?:follow|on|operat)\w*|(?:are|is) (?:follow|operat)\w*)\b'

    $maxLead = [int](D $cfg 'maxLeadDays')
    if (-not $maxLead) { $maxLead = 7 }
    # A closing for the week after next is news now, and will be wanted then.
    # The window keeps out a date from a year ago, or one that was misread.
    $posted = $PostedAt.Date
    $inReach = { param($d, $most) $lead = [int]($d - $posted).TotalDays; $lead -ge -1 -and $lead -le $(if ($most) { $most } else { $maxLead }) }

    $out = New-Object System.Collections.ArrayList
    $undated = ''; $undatedKind = ''; $undatedText = ''; $undatedAt = -1; $at = -1; $openSaid = $false; $openAbout = ''; $back = $null
    $new = { param($kind, $day, $line, $undo)
        [pscustomobject]@{ Kind = $kind; Date = $day; Line = $line; Undo = [bool]$undo; About = ''; Weak = $false; Ongoing = $false; Extra = $false; Again = $false; Like = ''; At = -1; Shut = $false; Net = $false } }
    foreach ($rawLine in ($text -split "`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -lt 8 -and $line -notmatch '^\W*closed\W*$') { continue }
        foreach ($sentence in (Split-AlertSentences $line)) {
            $at++
            foreach ($r in @(Read-AlertSentence -Sentence $sentence -PostedAt $PostedAt -Rules $Rules -SchoolId $SchoolId)) {
                if (-not $r) { continue }
                if (-not @($r.Days).Count) {
                    if (D $r 'Back') { if (-not $back) { $back = $r } }
                    elseif ($r.Kind -eq 'open') { $openAbout = $(if ($openSaid -and $openAbout -ne [string](D $r 'About')) { '' } else { [string](D $r 'About') }); $openSaid = $true }
                    elseif ($sheet -and ($(if (D $r 'Like') { D $r 'Like' } else { $r.Kind }) -ne 'closed' -or (Get-PlainAlertText $sentence) -notmatch '\b(?:are|is|will be|now)\b')) { continue }
                    elseif ($undated -ne 'closed') { $undated = $r.Kind; $undatedKind = $(if (D $r 'Like') { D $r 'Like' } else { $r.Kind }); $undatedText = Get-PlainAlertText $sentence; $undatedAt = $at }
                }
                foreach ($d in @($r.Days)) {
                    if (-not (& $inReach $d $(if ($r.Kind -eq 'open') { $script:OpenLeadDays } else { 0 }))) { continue }
                    [void]$out.Add([pscustomobject]@{ Kind = $r.Kind; Date = $d; Line = $line; Undo = [bool]$r.Undo; About = [string]$r.About; Weak = $false
                                                      Ongoing = [bool]$r.Ongoing; Extra = [bool](D $r 'Extra'); Again = [bool](D $r 'Again'); Like = [string](D $r 'Like'); At = $at; Shut = ((Get-PlainAlertText $sentence) -match '\bclos(ed|ing|ure)\b'); Net = [bool](D $r 'Net') })
                }
            }
        }
    }

    $short = [regex]::Replace($text, '\s*\n\s*', ' ')
    if ($short.Length -gt 300) { $short = $short.Substring(0, 297) + '...' }

    # "SCHOOLS CLOSED", and no day anywhere near it. Use the one other day the
    # post names, or else today and tomorrow, and leave it to the parent.
    # "Good morning. All schools are on a two-hour delay due to icy roads."
    if ($undated -eq 'delayed_opening' -and -not $out.Count -and $short -match '^\W*(?:(?:edison|[a-z]+)\W+(?:township\W+)?(?:families|community|parents)\W+)?good\s+morning\b') {
        [void]$out.Add((& $new 'delayed_opening' $posted $short $false))
    } elseif ($undated -and -not $out.Count) {
        $days = @(); $own = @(); $named = $false; $k = -1
        foreach ($rawLine in ($text -split "`n")) {
            if ($rawLine.Trim().Length -lt 8 -and $rawLine.Trim() -notmatch '^\W*closed\W*$') { continue }
            foreach ($sentence in (Split-AlertSentences $rawLine.Trim())) {
                $k++
                $low = Get-PlainAlertText $sentence
                $runs = @(Get-DayRuns $low $PostedAt $Rules | Where-Object { $_ -and -not $_.Week -and @($_.Days | Where-Object { $_ -gt $posted }).Count })
                if (-not $runs.Count) { continue }
                $close = @($runs | Where-Object { @($_.Days | Where-Object { $_ -gt $posted -and (& $inReach $_ 7) }).Count })
                $near = if ($close.Count) { @($close[0].Days) } else { @() }
                # "Schools closed. Tuesday, February 2" and "Friday is a
                # workday. Students do not report" are about that day. "Schools
                # are closed. The game is moved to Thursday" is about today.
                $left = [regex]::Replace($low, '\b(january|february|march|april|june|july|august|september|october|november|december|jan|feb|mar|apr|may|jun|jul|aug|sept?|oct|nov|dec|(mon|tues?|wed|wednes|thu|thurs?|fri|satur|sun)(day)?|today|tomorrow|on|for|and|the)\b|[^a-z]+', ' ')
                $bare = @($left.Trim().Split(' ') | Where-Object { $_ }).Count -lt 2
                if ($bare -or ($k -lt $undatedAt -and $undatedText -match '\bthat day\b') -or ($k -le $undatedAt -and -not (Edit-AlertText $Rules $low (DA $cfg 'things') ' thing ').Contains('thing'))) { $named = $true; $own += $near }
                else { $days += $near }
            }
        }
        $said = if ($named) { $own } else { $days + @($posted, $posted.AddDays(1)) }
        foreach ($d in @($said | Select-Object -Unique)) { [void]$out.Add((& $new 'check' $d $short $false)) }
    } elseif ($undated -and
        # "Spring Break is March 22-26. No school."
        -not ($undated -eq 'closed' -and @($out | Where-Object { $_.Net -and $_.At -le $undatedAt }).Count) -and
        # The same news once more, in Spanish, where no day is read.
        -not ($undatedKind -eq 'check' -and $undatedText -match "\b(?:clases?|escuelas?|horas?|retraso|tard[i$([char]0xED)]a|tempran[ao])\b" -and @($out | Where-Object { $_.Kind -ne 'open' }).Count) -and
        -not @($out | Where-Object { $_.Ongoing -or (($_.Kind -eq $undatedKind -or ($undatedKind -ne 'closed' -and $_.Like -eq $undatedKind)) -and $undatedKind -ne 'check' -and -not $_.Undo) -or ($_.Kind -eq 'closed' -and ($undated -eq 'closed' -or $_.Date -le $posted)) }).Count) {
        $near = @($out | Where-Object { $_.Date -ge $posted })
        # "The delay on Tuesday is cancelled", "We had planned a delay for
        # tomorrow; however, there will be no school".
        $off = @($near | Where-Object { ($_.Kind -eq 'check' -and $_.Undo) -or
            ($undated -eq 'closed' -and $undatedAt -ge $_.At -and $_.Kind -ne 'open' -and ($_.Kind -ne 'check' -or $_.Shut)) })
        if ($off.Count) {
            # "UPDATE: schools are now closed. The two-hour delay announced for
            # Tuesday is no longer in effect." The one day it names is the day.
            $one = $undated -eq 'closed' -and @($near | ForEach-Object { $_.Date } | Sort-Object -Unique).Count -eq 1
            foreach ($a in $near) { $a.Kind = $(if ($one) { 'closed' } else { 'check' }); $a.Line = $short; $a.Undo = $false }
        } else {
            # "Schools are closed and will reopen on Thursday": closed from the
            # day it was posted until then. "Schools are closed. There will be
            # a two-hour delay tomorrow": closed today, by the look of it.
            $backs = @($near | Where-Object { $_.Kind -eq 'open' -and -not $_.Extra -and $_.Date -gt $posted } | ForEach-Object { $_.Date } | Sort-Object)
            $far = $backs.Count -and ($backs[0] - $posted).TotalDays -gt 7
            $holiday = Test-AlertText $Rules $undatedText ([string](D $cfg 'nextDay'))
            $sure = $backs.Count -and -not $far -and $undated -eq 'closed' -and -not $holiday -and -not @($out | Where-Object { $_.Kind -eq 'check' }).Count -and
                    ((Test-AlertText $Rules $undatedText ([string](D $cfg 'thisDay'))) -or
                     $undatedText -match '\b(are|is|now|remain|stay)\s+(now\s+|still\s+|all\s+)?closed\b|\bschools? closed\b')
            if (-not ($far -and $holiday)) {
                # "Schools will not be closed today. We will open on a two-hour delay."
                $undo = @($near | Where-Object { $_.Date -eq $posted -and $_.Undo }).Count -gt 0
                if ($undo) { $rest = @($out | Where-Object { $_.Date -ne $posted }); $out = New-Object System.Collections.ArrayList; foreach ($a in $rest) { [void]$out.Add($a) } }
                $stop = if ($backs.Count -and -not $far) { $backs[0] } else { $posted.AddDays(2) }
                for ($d = $posted; $d -lt $stop; $d = $d.AddDays(1)) {
                    if (-not @($out | Where-Object { $_.Date -eq $d -and $_.Kind -ne 'check' }).Count) { [void]$out.Add((& $new $(if ($sure) { 'closed' } else { 'check' }) $d $short $undo)) }
                }
            }
        }
    }

    # "Schools will be closed Tuesday. We will reopen on Thursday."
    $shut = @($out | Where-Object { $_.Kind -eq 'closed' } | ForEach-Object { $_.Date } | Sort-Object)
    if ($shut.Count) {
        $again = @($out | Where-Object { $_.Kind -eq 'open' -and -not $_.Extra -and $_.Date -gt $shut[-1] } | Sort-Object Date)
        $between = 0
        if ($again.Count) { for ($d = $shut[-1].AddDays(1); $d -lt $again[0].Date; $d = $d.AddDays(1)) { if ([int]$d.DayOfWeek % 6) { $between++ } } }
        if ($again.Count -and ($again[0].Again -or $between -lt 2)) {
            for ($d = $shut[-1].AddDays(1); $d -lt $again[0].Date; $d = $d.AddDays(1)) {
                [void]$out.Add((& $new 'check' $d $short $false))
            }
        }
    }

    # "Winter break has been extended. Students will return on January 11."
    if (Test-AlertText $Rules (Get-PlainAlertText $text) ([string](D $cfg 'laterBack'))) {
        $late = $null
        foreach ($sentence in (Split-AlertSentences ([regex]::Replace($text, '\s*\n\s*', ' ')))) {
            $low = Get-PlainAlertText $sentence
            $m = [regex]::Match($low, '\b(?:return\w*|re-?open\w*|resum\w*|first day back|back)\b')
            if (-not $m.Success) { continue }
            $runs = @(Get-DayRuns $low.Substring($m.Index) $PostedAt $Rules | Where-Object { $_ -and -not $_.Week })
            if ($runs.Count) { $late = @($runs[-1].Days)[-1] }
        }
        if ($late -and $late -le $posted.AddDays(21)) {
            for ($d = $posted.AddDays(1); $d -lt $late; $d = $d.AddDays(1)) {
                if ([int]$d.DayOfWeek % 6 -and -not @($out | Where-Object { $_.Date -eq $d }).Count) { [void]$out.Add((& $new 'check' $d $short $false)) }
            }
        }
    }

    # "Correction: that was sent by mistake. Schools are open." Whatever it
    # takes back is no longer certain; on its own it says nothing.
    $about = if ($out.Count) { '' } else { Edit-AlertText $Rules (Get-PlainAlertText $text) (DA $cfg 'things') ' thing ' }
    if (-not $out.Count -and (Test-AlertText $Rules $about ([string](D $cfg 'correction'))) -and
        ($about -notmatch 'thing' -or $about -match '\b(clos\w+|delay\w*|dismiss\w*|no school|snow day)\b')) {
        return @(@($posted, $posted.AddDays(1)) | ForEach-Object {
            $w = & $new 'check' $_ $short $true; $w.Weak = $true; $w })
    }

    # "The two-hour delay has been cancelled. School will start at the regular
    # time", "We have reversed our decision": of whatever was said before.
    if (-not $out.Count -and ($back -or ($text.Length -le 400 -and (($openSaid -and (Test-AlertText $Rules (Get-PlainAlertText $text) ([string](D $cfg 'openAgain')))) -or ($about -notmatch 'thing' -and (Test-AlertText $Rules $about ([string](D $cfg 'changed')))))))) {
        return @(@($posted, $posted.AddDays(1)) | ForEach-Object {
            $w = & $new $(if ($back -and $openSaid) { 'open' } else { 'check' }) $_ $short $true; $w.Weak = $true
            $w.About = $(if ($back) { [string]$back.About } else { $openAbout }); $w })
    }

    # "This is a test of the notification system. All schools closed."
    if ($text -match '\bthis is (?:only )?a test\b|\bapril fools?\b') { foreach ($a in $out) { if ($a.Kind -ne 'open') { $a.Kind = 'check' } } }

    # "The delay for tomorrow is cancelled. Schools will open on time."
    if ($openSaid) { foreach ($a in $out) { if ($a.Kind -eq 'check' -and $a.Undo) { $a.Kind = 'open' } } }

    # One post, one verdict a day. Something definite beats "back to normal",
    # which beats "not decided" - unless nothing was taken back.
    $weigh = { param($a)
        if ($a.Kind -in @('closed', 'delayed_opening', 'early_dismissal')) { 3 }
        elseif ($a.Kind -eq 'check' -and -not $a.Undo -and -not $a.Net) { 2 }
        elseif ($a.Kind -eq 'open') { 1 } else { 0 } }
    # "A post says that schools are closed tomorrow. Schools are open tomorrow."
    # Both of one day: neither is to be believed.
    $twice = @($out | Where-Object { $_.Kind -eq 'closed' } | ForEach-Object { $_.Date } | Where-Object { $day = $_; @($out | Where-Object { $_.Kind -eq 'open' -and $_.Date -eq $day }).Count })
    if ($twice.Count) {
        $out = @($out | Where-Object { $_.Kind -ne 'open' -or $twice -notcontains $_.Date })
        foreach ($a in $out) { if ($a.Kind -eq 'closed' -and $twice -contains $a.Date) { $a.Kind = 'check'; $a.Line = $short } }
    }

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

        # One that is only about an older post must not take the place of news.
        $key = ('{0}|{1}|{2}|{3}' -f $sid, $a.kind, $a.date, [bool](D $a 'weak'))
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
    # A correction that names no day counts only against something.
    $all = @($all | Where-Object {
        $u = $_
        -not (D $u 'weak') -or @($all | Where-Object {
            -not (D $_ 'weak') -and $_.date -eq $u.date -and (-not (D $u 'about') -or $_.kind -eq (D $u 'about')) -and [datetime](D $_ 'postedAt') -lt [datetime](D $u 'postedAt') -and
            (Get-AlertSchoolId $_) -eq (Get-AlertSchoolId $u) }).Count })
    # "Closed until further notice" ends with the first day they are back.
    $all = @($all | Where-Object {
        $a = $_
        -not (D $a 'ongoing') -or -not @($all | Where-Object {
            $_.kind -eq 'open' -and [string]$_.date -le [string]$a.date -and [datetime](D $_ 'postedAt') -gt [datetime](D $a 'postedAt') -and
            (Get-AlertSchoolId $_) -eq (Get-AlertSchoolId $a) }).Count })
    foreach ($u in @($all | Where-Object { [bool](D $_ 'undo') })) {
        $uAt = [datetime](D $u 'postedAt'); $uSid = Get-AlertSchoolId $u
        $old = @($all | Where-Object {
            $_.date -eq $u.date -and [datetime](D $_ 'postedAt') -lt $uAt -and
            (Get-AlertSchoolId $_) -eq $uSid -and $(if ($u.kind -eq 'open' -or (D $u 'weak')) { -not (D $u 'about') -or $_.kind -eq (D $u 'about') } else { $_.kind -ne 'closed' }) })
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

    # It has found what it is about. The schools' feeds are merged with the
    # district's later on, and by then that is gone.
    $kept = @($kept | ForEach-Object {
        if (-not (D $_ 'weak')) { $_ }
        elseif ($_ -is [System.Collections.IDictionary]) { $c = @{}; foreach ($k in @($_.Keys)) { if ($k -ne 'weak') { $c[$k] = $_[$k] } }; $c }
        else { $_ | Select-Object -Property * -ExcludeProperty weak }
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
        $today = (Get-DistrictMoment -Raw $Now.ToString('o') -TimeZone $TimeZone).Date
        $age = ($today - $posted.Date).TotalDays
        # A make-up day is named months ahead, in the post about the snow day.
        if ($age -gt $script:OpenLeadDays) { continue }
        $full = [regex]::Replace([string](Convert-HtmlToText $status), '\s*\n\s*', ' ')
        if ($full.Length -gt 1200) { $full = $full.Substring(0, 1200) }

        foreach ($a in (Get-AlertsFromPost -Status $status -PostedAt $posted.DateTime -Rules $Rules -SchoolId $SchoolId)) {
            # An old post counts only for a day that is still to come.
            if ($age -gt $fresh -and $a.Date -lt $today) { continue }
            $rec = [ordered]@{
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
            }
            if ($a.About) { $rec.about = $a.About }
            if ($a.Weak) { $rec.weak = $true }
            if ($a.Ongoing) { $rec.ongoing = $true }
            if ($a.Again) { $rec.again = $true }
            if ($full -ne $a.Line) { $rec.full = $full }
            [void]$out.Add($rec)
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
