# Calendar.ps1 - iCalendar parsing and district event classification.

Set-StrictMode -Version Latest

function Expand-IcsLines {
    # RFC 5545 line unfolding: a CRLF followed by space/tab continues the line.
    param([Parameter(Mandatory)][string] $Text)
    return ($Text -replace "\r?\n[ \t]", '')
}

function Get-IcsEvents {
    <#
      Parses VEVENT blocks. Returns objects with:
        Uid, Summary, Description, Location, Start (date), End (date, INCLUSIVE),
        AllDay, StartTime/EndTime (for timed events)

      NOTE on all-day events: RFC 5545 DTEND is EXCLUSIVE. An event covering
      only Nov 26 is stored DTSTART=20261126 DTEND=20261127. We normalise End
      to the last day actually covered, so a one-day event has Start -eq End.
      Getting this wrong shifts every break by a day, so it is tested.
    #>
    param([Parameter(Mandatory)][string] $Ics)

    $text = Expand-IcsLines $Ics
    $out = New-Object System.Collections.ArrayList

    foreach ($m in [regex]::Matches($text, '(?s)BEGIN:VEVENT(.*?)END:VEVENT')) {
        $body = $m.Groups[1].Value

        $uid   = Get-IcsProp $body 'UID'
        $sum   = Unescape-IcsText (Get-IcsProp $body 'SUMMARY')
        $desc  = Unescape-IcsText (Get-IcsProp $body 'DESCRIPTION')
        $loc   = Unescape-IcsText (Get-IcsProp $body 'LOCATION')

        $dtStartRaw = Get-IcsPropRaw $body 'DTSTART'
        $dtEndRaw   = Get-IcsPropRaw $body 'DTEND'
        if (-not $dtStartRaw) { continue }

        $allDay = ($dtStartRaw.Params -match 'VALUE=DATE') -or ($dtStartRaw.Value -match '^\d{8}$')

        $start = Parse-IcsDate $dtStartRaw.Value
        if (-not $start) { continue }

        $end = $start
        if ($dtEndRaw -and $dtEndRaw.Value) {
            $e = Parse-IcsDate $dtEndRaw.Value
            if ($e) {
                if ($allDay) {
                    # exclusive -> inclusive
                    $e = $e.AddDays(-1)
                    if ($e -lt $start) { $e = $start }
                }
                $end = $e
            }
        }

        $startTime = $null; $endTime = $null
        if (-not $allDay) {
            $startTime = $start.ToString('HH:mm')
            if ($dtEndRaw -and $dtEndRaw.Value) {
                $e2 = Parse-IcsDate $dtEndRaw.Value
                if ($e2) { $endTime = $e2.ToString('HH:mm') }
            }
        }

        [void]$out.Add([pscustomobject]@{
            Uid         = $uid
            Summary     = $sum
            Description = $desc
            Location    = $loc
            Start       = $start.Date
            End         = $end.Date
            AllDay      = [bool]$allDay
            StartTime   = $startTime
            EndTime     = $endTime
        })
    }
    return $out.ToArray()
}

function Get-IcsPropRaw {
    param([string] $Body, [string] $Name)
    $m = [regex]::Match($Body, ('(?m)^' + [regex]::Escape($Name) + '([^:\r\n]*):(.*)$'))
    if (-not $m.Success) { return $null }
    return [pscustomobject]@{
        Params = $m.Groups[1].Value
        Value  = $m.Groups[2].Value.Trim()
    }
}

function Get-IcsProp {
    param([string] $Body, [string] $Name)
    $r = Get-IcsPropRaw $Body $Name
    if ($r) { return $r.Value }
    return ''
}

function Unescape-IcsText {
    param([string] $S)
    if (-not $S) { return '' }
    $S = $S -replace '\\n', "`n" -replace '\\N', "`n"
    $S = $S -replace '\\,', ',' -replace '\\;', ';'
    $S = $S -replace '\\\\', '\'
    return $S.Trim()
}

function Parse-IcsDate {
    param([string] $V)
    if (-not $V) { return $null }
    $V = $V.Trim()
    $fmts = @('yyyyMMddTHHmmssZ', 'yyyyMMddTHHmmss', 'yyyyMMdd')
    foreach ($f in $fmts) {
        [datetime] $d = [datetime]::MinValue
        $styles = if ($f -eq 'yyyyMMddTHHmmssZ') {
            [System.Globalization.DateTimeStyles]::AdjustToUniversal
        } else {
            [System.Globalization.DateTimeStyles]::None
        }
        if ([datetime]::TryParseExact($V, $f, [cultureinfo]::InvariantCulture, $styles, [ref]$d)) {
            return $d
        }
    }
    return $null
}

# ---------------------------------------------------------------- classification

<#
  Event kinds used by the answer engine. Order matters: the first matching
  rule wins, so the more specific patterns come first.

    closed            - no school for students or staff
    early_dismissal   - school opens as usual, dismisses early
    single_session    - district's term for a shortened (AM-only style) day
    delayed_opening   - school starts late
    no_school_students - staff in, students out (PD day etc.)
    break             - multi-day recess
    last_day / first_day
    check             - may be a day off, and the title does not settle it
    event             - everything else (concerts, picture day, ...)
#>
# The rules themselves live in ingest/rules/intents.json, because the app
# reads calendars too now - for any district it has no stored copy of - and
# the two have to agree about what "Early Dismissal" means. Loaded once on
# first use; the fallback below is only for a caller that has no rules file.
$script:EventRules = $null

function Initialize-EventRules {
    param($Rules)
    $loaded = New-Object System.Collections.ArrayList
    foreach ($r in @($Rules)) {
        $kind = [string](D $r 'kind'); $pat = [string](D $r 'pattern')
        if ($kind -and $pat) { [void]$loaded.Add(@{ Kind = $kind; Pattern = $pat }) }
    }
    if ($loaded.Count) { $script:EventRules = $loaded.ToArray() }
}

function Get-DefaultEventRules {
    return @(
        @{ Kind = 'check'; Pattern = '\b(?:early\s+(?:dismissal|release|out)|half[\s-]*day|delayed\s+opening|late\s+start|single\s+session|no\s+school|student\s+holiday|day\s+off)\b\W*(?:(?:is|has\s+been)\s+)?(?:cancel+ed|postponed)\b|^\W*cancel+ed\W+(?:early\s+(?:dismissal|release|out)|half|delayed|late\s+start|single|no\s+school|student\s+holiday)\b' }
        @{ Kind = 'event'; Pattern = '\bclosed\s+(?:session|campus|meeting|practice|rehearsal|captioning)\b|\bhalf[\s-]*day\s+(?:pre-?k|preschool|kinder\w*|programs?|camps?|field|trips?|sessions?|workshops?)\b|\bno\s+early\s+(?:dismissal|release|out)\b' }
        @{ Kind = 'delayed_opening'; Pattern = 'delayed\s+opening|late\s+(?:start|arrival|opening)|delayed\s+start|\b(?:[1-3]|one|two|three)[\s-]*(?:hour|hr)s?[\s-]+(?:delay|late)' }
        @{ Kind = 'early_dismissal'; Pattern = 'early\s+dismissal|early\s+release|\b(?:minimum|abbreviated|shortened)\s+(?:school\s+)?days?\b|\bearly[\s-]+out\b|\bhalf[\s-]*days?\b|(?:\b1/2|\u00bd)[\s-]*day|\bnoon\s+(?:dismissal|release)\b|\b(?:dismiss|releas)\w*\s+(?:\w+\s+){0,3}early\b' }
        @{ Kind = 'single_session'; Pattern = 'single\s+session' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no\s+school|schools?\s+closed)\b).*\b(?:(?:returns?|returning|resumes?|re-?opens?|back|first\s+day)\b[^,;(]*\b(?:after|from|following)|before)\s+(?:\w+\s+){0,2}(?:break|recess|vacation|holidays?)\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no\s+school|schools?\s+closed)\b).*(?:\b(?:break|recess|vacation)\s+(?:camps?|clubs?|programs?|reading|packets?|trips?|clinics?|practices?|duty|hours|bible|fitness)\b|\bbreak\s*danc|\bbreak\s+(?:the|a|an)\b|\b(?:indoor|outdoor|lunch|coffee)\s+(?:and\s+)?(?:break|recess)\b)' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no\s+school|schools?\s+closed)\b)(?!.*\bstudent).*(?:\bholidays?\b.*\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b|\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b.*\bholidays?\b|\bhappy\s+holidays|\bholidays?\s+around\b)' }
        @{ Kind = 'break'; Pattern = '\b(recess|break|vacation)\b' }
        @{ Kind = 'check'; Pattern = '\bno\s+school\W+(?:for\s+)?(?:pre-?k|preschool|kinder\w*|grades?|(?:elementary|middle|high)\s+schools?|\d+(?:st|nd|rd|th)\s+grade)\b|\bno\s+(?:pre-?k|preschool|kindergarten)\b' }
        @{ Kind = 'closed'; Pattern = '\b(?:students?\s*(?:/|&|and|,)\s*(?:teacher|staff|faculty|employee)s?''?s?|(?:teacher|staff|faculty|employee)s?''?s?\s*(?:/|&|and|,)\s*students?)\s+holidays?\b(?=\s*(?:$|[-\u2013\u2014:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no\s+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))' }
        @{ Kind = 'no_school_students'; Pattern = 'no\s+school\s+for\s+students|students?\s+do\s+not\s+report|staff\s+(only|development|in-?service)|professional\s+development\s+day|\bno\s+students?\b|\b(?:student|pupil)[\s-]*free\s+day|\bnon-?\s*(?:student|instructional|attendance|school)\s+day|\bstudents?\s+(?:day\s+)?off\b(?![\s-]*(?:campus|site))|\bstudents?\s+holidays?\b(?=\s*(?:$|[-\u2013\u2014:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no\s+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))|\b(?:teacher|staff|faculty|employee)s?''?s?\s+(?:only\s+)?(?:work\s*days?|planning\s+days?|prep(?:aration)?\s+days?|in-?service)\b|\bin-?service\s+days?\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no\s+school|schools?\s+closed)\b).*\b(?:library|libraries|registration|enrollment|applications?|store|shop|pool|gym|gymnasium|playground|field|track|courts?|stadium|parking|lot|cafeteria|kitchen|clinic|window|portal|survey|lottery|sign-?ups?|sales?|nominations?|voting|polls?|orders?|road|street|entrance|theater|auditorium|center|museum)\b.*\bclos(?:ed|es|ing)\b' }
        @{ Kind = 'check'; Pattern = '^(?!.*\b(?:no\s+school|schools?\s+closed)\b)(?!.*\bschools?\b).*\boffices?\s+(?:(?:is|are|will\s+be)\s+)?closed\b' }
        @{ Kind = 'closed'; Pattern = 'schools?(?:\s*(?:,|and|&|/)\s*(?:(?:all|district|administrative)\s+)*(?:offices?|buildings?|facilities))*\s+(?:(?:is|are|will\s+be)\s+)?clos(?:ed|ing|ure)|no\s+(?:school|classes)\b|\b(?:schools?|classes)\s+(?:(?:is|are)\s+)?cancel+ed|(?:^|[-\u2013\u2014:,;(*!/&]\s*|\b(?:day|holiday|all|district(?:wide)?|buildings?|campus(?:es)?|elementary|middle|high|academy|is|are|be|friday|monday)\s+)closed\b|\bholidays?\b(?=\s*(?:$|[-\u2013\u2014:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no\s+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))' }
        @{ Kind = 'last_day'; Pattern = 'last\s+day\s+of\s+school' }
        @{ Kind = 'first_day'; Pattern = 'first\s+day\s+of\s+school|schools?\s+open\b' }
        @{ Kind = 'check'; Pattern = '\bholidays?\b|\bdismissal\b|\bclos(?:ed|ure)\b|\bday\s+off\b|\bp\.?d\.?\s+day\b|^\W*p\.?d\.?\W*$|\bprofessional\s+(?:development|learning)\b|\bin-?service\b|\bwork\s*days?\b|\b(?:records?|grading|planning|institute|comp(?:ensation)?|exchange|flex|furlough)\s+days?\b|\b(?:parent|teacher)\S*\s+conference\s+days?\b|\bnjea\b|\bteachers?''?\s+convention\b|\b(?:remote|virtual|distance|asynchronous)\s+(?:learning|instruction|days?)\b|\be-?learning\b' }
        @{ Kind = 'check'; Pattern = '\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\b.{0,25}\bmake[\s-]*up\b|\bmake[\s-]*up\b.{0,25}\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\b|\b(?:snow|weather|storm|hurricane|calamity)\s+days?\b(?!.*\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b)' }
        @{ Kind = 'check'; Pattern = '(?:^|[-\u2013\u2014:]\s*)(?:labor\s+day|columbus\s+day|indigenous\s+peoples?''?s?\s+day|veterans?''?s?\s+day|thanksgiving(?:\s+day)?|christmas(?:\s+(?:day|eve))?|new\s+year''?s?''?(?:\s+(?:day|eve))?|(?:dr\.?\s+)?martin\s+luther\s+king(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|m\.?l\.?k\.?(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|president''?s?''?\s+day|washington''?s\s+birthday|good\s+friday|easter\s+monday|memorial\s+day|juneteenth|independence\s+day|rosh\s+hashan?ah?|yom\s+kippur|eid(?:[\s-]+(?:al|ul)[\s-]+\w+)?|diwali|lunar\s+new\s+year|passover|election\s+day|c[eé]sar\s+ch[aá]vez\s+day|lincoln''?s\s+birthday|patriots''?\s+day)(?:\s*(?:/|&|and|-|\u2013)\s*(?:labor\s+day|columbus\s+day|indigenous\s+peoples?''?s?\s+day|veterans?''?s?\s+day|thanksgiving(?:\s+day)?|christmas(?:\s+(?:day|eve))?|new\s+year''?s?''?(?:\s+(?:day|eve))?|(?:dr\.?\s+)?martin\s+luther\s+king(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|m\.?l\.?k\.?(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|president''?s?''?\s+day|washington''?s\s+birthday|good\s+friday|easter\s+monday|memorial\s+day|juneteenth|independence\s+day|rosh\s+hashan?ah?|yom\s+kippur|eid(?:[\s-]+(?:al|ul)[\s-]+\w+)?|diwali|lunar\s+new\s+year|passover|election\s+day|c[eé]sar\s+ch[aá]vez\s+day|lincoln''?s\s+birthday|patriots''?\s+day))?(?:\s*\(?\s*observed\s*\)?)?\s*$' }
    )
}

function Get-EventKind {
    <#
      What a calendar entry means - decided from its title and nothing else.

      The description used to count too, and it cost a real wrong answer.
      One district's theatre evening came with a description that was a slab
      of pasted Microsoft Word markup; buried in the stylesheet was
      "page-break", which matched the rule for a school break. The app would
      have told a parent their child had the day off to watch a play.

      Descriptions are whatever somebody pasted in. The title is the entry.
      Missing a closing that was only ever mentioned in a description is a
      miss; inventing one is a parent keeping a child at home.

      $Description is still accepted so callers need not change, and ignored.
    #>
    param([string] $Summary, [string] $Description = '')
    if (-not $script:EventRules) { $script:EventRules = Get-DefaultEventRules }
    $hay = ([string]$Summary).ToLowerInvariant() -replace "[\u2018\u2019]", "'"
    foreach ($r in $script:EventRules) {
        if ($hay -match $r.Pattern) { return $r.Kind }
    }
    return 'event'
}

function Test-EventClosesSchool {
    param([string] $Kind)
    return ($Kind -in @('closed', 'break'))
}

function Get-EventTitleClean {
    <# Strips the district's "Districtwide: " / "MON - " style prefixes. #>
    param([string] $Summary)
    $s = $Summary
    $s = [regex]::Replace($s, '^\s*districtwide\s*:\s*', '', 'IgnoreCase')
    $s = [regex]::Replace($s, '^\s*(MON|TUE|TUES|WED|THU|THUR|THURS|FRI|SAT|SUN)\s*[-–]\s*', '', 'IgnoreCase')
    $s = [regex]::Replace($s, '^\s*\d{1,2}:\d{2}\s*(am|pm)\s*[-–]\s*', '', 'IgnoreCase')
    return $s.Trim()
}
