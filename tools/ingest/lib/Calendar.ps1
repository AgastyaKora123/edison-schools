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
                # An end at midnight is the end of the day before, too.
                if ($allDay -or (-not $e.TimeOfDay.Ticks -and $e -gt $start)) {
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

function Get-DistrictZone {
    # Named one way on Windows and another everywhere else.
    try { return [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time') }
    catch { return [TimeZoneInfo]::FindSystemTimeZoneById('America/New_York') }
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
            # 8 in the evening on the 25th in New Jersey is written as the
            # 26th.
            if ($f.EndsWith('Z')) { return [TimeZoneInfo]::ConvertTimeFromUtc([datetime]::SpecifyKind($d, 'Utc'), (Get-DistrictZone)) }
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
        @{ Kind = 'event'; Pattern = '^(?!.*\bcancel).*(?:\b(?:hearings?|town\s+halls?|forums?|workshops?|surveys?|meetings?|committees?|task\s+force|discussion|proposed|proposal|vote\s+on)\b.*\bschools?\s+(?:closings?|closures?|consolidations?)\b|\bschools?\s+(?:closings?|closures?|consolidations?)\W+(?:\w+\s+)?(?:hearings?|town\s+halls?|forums?|surveys?|workshops?|information(?:al)?|meetings?|committees?|task\s+force|discussion|vote|proposals?)\b)' }
        @{ Kind = 'check'; Pattern = '\b(?:early[\s-]+(?:dismissal|release|out)|half[\s-]*day|delayed[\s-]+opening|late[\s-]+start|single\s+session|no[\s-]+school|student\s+holiday|day\s+off)\b\W*(?:(?:is|has\s+been)\s+)?(?:cancel+ed|postponed)\b|^\W*cancel+ed\W+(?:early[\s-]+(?:dismissal|release|out)|half|delayed|late[\s-]+start|single|no[\s-]+school|student\s+holiday)\b' }
        @{ Kind = 'event'; Pattern = '\b(?:dismissal|release|opening|start|arrival)\s+drills?\b|\b(?:athletes?|teams?)\b.{0,20}\bearly\s+(?:release|dismissal)|\bearly\s+(?:release|dismissal)\s+for\s+(?:[\w-]+\s+){0,3}(?:athletes?|teams?|meets?|games?|tournaments?|trips?)\b|\bclosed[\s-]+toed?\b|\bclosed\s+(?:session|campus|meeting|practice|rehearsal|captioning)\b|\bhalf[\s-]*day\s+(?:pre-?k|preschool|kinder\w*|programs?|camps?|field|trips?|sessions?\s+(?:for|of|with)|workshops?)\b|\bno\s+early[\s-]+(?:dismissal|release|out)\b|\bno\s+(?:late|delayed)\s+(?:start|opening|arrival)s?\b|\bno\s+half[\s-]*days?\b|\bno\s+single\s+session\b|\bno[\s-]+school\s+(?:newsletters?|suppl(?:y|ies)|nurse|board|store|lunch|pictures?|bus(?:es)?|uniforms?)\b|\bschools?\s+closed\s+to\s+(?:visitors|the\s+public)\b' }
        @{ Kind = 'event'; Pattern = '\b(?:early[\s-]+(?:dismissal|release)|late[\s-]+(?:start|arrival)|delayed[\s-]+opening|(?:hour|hr)\s+delay|(?:school\s+)?closings?)\s+(?:(?:permission|announcement|information|safety)\s+)?(?:schedules?\s+(?:posted|available|reminder|review)|nights?|surveys?|forms?|slips?|procedures?|polic\w+|requests?|protocols?|drills?|test|notes?|passes)\b(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)|\b(?:skating|pizza|dance|swim)\s+party\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed|student\s+holiday|early|late|delay\w*|half)\b).*(?:\bclosed\s+to\s+(?:the\s+)?(?:public|visitors)\b|\b(?:executive|board|work)\s+sessions?\b.*\bclosed\b|\b(?:pantry|weight\s+room|swim|pool|library|gym|store|track|cafeteria)\b.*\bclosed\b|\b(?:staff|teacher|professional)\b.*\b(?:council|committee|advisory)\b(?!.*\bno\s+students?\b))' }
        @{ Kind = 'closed'; Pattern = '\b(?:no[\s-]+(?:school|classes)|schools?\s+closed|students?\s+holiday|(?:winter|spring|fall|thanksgiving)\s+break)\b.*(?:\b|\W)(?:(?:half|1/2|\u00bd)[\s-]*days?|early[\s-]+(?:dismissal|release|out))\b.{0,25}\b(?:teachers?|staff|employees?|faculty|personnel|custod\w+|office)\b|\b(?:no[\s-]+(?:school|classes)|schools?\s+closed|students?\s+holiday|(?:winter|spring|fall|thanksgiving)\s+break)\b.*\b(?:teachers?|staff|employees?|faculty|personnel|offices?)\b.{0,15}(?:\b|\W)(?:(?:half|1/2|\u00bd)[\s-]*days?|early[\s-]+(?:dismissal|release|out))\b' }
        @{ Kind = 'check'; Pattern = '\bno[\s-]+school\s+for\s+(?:\w+\s+){0,3}(?:without|not\s+test\w*|who)\b|\bno[\s-]+school\s+(?:for\s+)?(?:9|1[0-2]|[1-8])(?:\s*(?:,|&|and)\s*(?:and\s+)?\d{1,2})+' }
        @{ Kind = 'check'; Pattern = '^(?!.*\bno[\s-]+early\b).*(?:\b(?:no[\s-]+school|schools?\s+closed)\b.*\b(?:half[\s-]*days?|early[\s-]+(?:dismissal|release))\b|\b(?:half[\s-]*days?|early[\s-]+(?:dismissal|release))\b.*\b(?:no[\s-]+school|schools?\s+closed)\b)' }
        @{ Kind = 'check'; Pattern = '^\W*(?:9|10|11)(?::[0-5]\d)?\s*(?:a\.?m\.?)?\s+(?:school\s+)?(?:start|opening|arrival)\b|\b(?:schools?|classes|students?)\s+(?:(?:day|will|to)\s+)*(?:opens?|starts?|begins?|arrives?|reports?)\s+(?:at\s+|@\s*)?(?:10|11)(?::[0-5]\d)?(?![\d:])|\b(?:schools?|classes|students?)\s+(?:(?:day|will)\s+)*(?:opens?|starts?|begins?)\s+(?:\w+\s+)?(?:hours?|minutes)\s+late\b' }
        @{ Kind = 'early_dismissal'; Pattern = '\bschools?\s+(?:(?:day|will)\s+)*(?:clos(?:e|es|ing)|ends?|dismiss(?:es)?|releases?|lets?\s+out)\s+(?:an?\s+|one\s+|two\s+|three\s+|[1-3]\s+)(?:hours?|hrs?)\s+early\b|\bschools?\s+(?:(?:day|will)\s+)*ends?\s+(?:at\s+|@\s*)(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])' }
        @{ Kind = 'closed'; Pattern = '\bno\s+(?:hay|habr[a\u00e1])\s+(?:clases?|escuela)\b|\bschools?\s+off\b(?!\s*(?:campus|site))|^\W*ski\s+week\W*$' }
        @{ Kind = 'check'; Pattern = '\bnon-?\s*student\s+(?:contact|work|report)\s+days?\b|^\W*(?:(?:parent|teacher|family|student|fall|spring|p/?t)[\s/&-]+)*conferences?\s+days?\W*$|\bsuspensi[o\u00f3]n\s+de\s+clases\b' }
        @{ Kind = 'early_dismissal'; Pattern = '\b(?:schools?(?:''s)?|classes|students)\s+(?:(?:is|are|day|will)\s+)*(?:out|ends?|let\s+out|released?)\s+(?:at\s+|@\s*)(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])|\b(?:noon|1[0-2]|1)(?::[0-5]\d)?\s*(?:p\.?m\.?)?\s+student\s+release\b' }
        @{ Kind = 'delayed_opening'; Pattern = '^\W*(?:delay\s+day|(?:one|two|three|[1-3])[\s-]*(?:hour|hr)\s+delay)\b|\bdelay\b\W+(?:one|two|three|[1-3])[\s-]*(?:hours?|hrs?)\b' }
        @{ Kind = 'check'; Pattern = '\bno[\s-]+school\s+(?:[ap]\.?m\.?)\b|\bno\s+(?:[ap]\.?m\.?)\s+(?:classes|school)\b|\bno\s+in-?\s?person\s+(?:school|classes|learning)\b|\bnon-?\s?(?:contract|pupil)\s+days?\b|\b(?:student|conference)s?\s+release\s+days?\b|\b(?:trade|curriculum)\s+days?\W*$|\bsynchronous\s+(?:learning\s+)?days?\b|^(?!.*\b(?:no[\s-]+school|closed|holiday|early|half|late|delay\w*|dismiss\w*)\b)(?!.*(?:1/2|\u00bd)).*(?:\b(?:teacher|staff|faculty|professional|classroom)s?''?s?\s+(?:workshop|learning|growth|collaboration|preparation|articulation|training|data|meeting)\s+days?|\b(?:professional|faculty|staff)\s+days?)\W*$|\bopening\s+day\s+for\s+(?:all\s+)?(?:staff|teachers|faculty)\b|\bschool(?:''s|\s+is)?\s+out\b(?=\s*(?:$|[-\u2013\u2014!,.(:]|for\s+(?!the\s+(?:summer|evening))))(?!\W*(?:early|at|@)\b)' }
        @{ Kind = 'closed'; Pattern = '^\W*off\W*$|\bno\s+schl?\b|\bnoschool\b' }
        @{ Kind = 'check'; Pattern = '^\W*presidents?''?s?''?\s+(?:weekend|break)\b' }
        @{ Kind = 'check'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*(?:\b(?:track|golf|tennis|volleyball|(?:foot|basket|base|soft)\s?ball|soccer|wrestling|swim(?:ming)?|bowling|lacrosse|hockey|cross\s+country|cheer(?:leading)?|gymnastics|powerlifting|rodeo|ffa|fccla|fbla|deca|hosa|uil|robotics|band|choir|orchestra|jv|varsity|sectionals?|regionals?|state\s+(?:finals|meet|tournament)|scholastic\s+bowl|quiz\s+bowl|field\s+trip)\b.*\b(?:early[\s-]+(?:dismissal|release|out)|releas\w*|dismiss\w*)\b|\b(?:early[\s-]+(?:dismissal|release|out)|releas\w*|dismiss\w*)\b.*\b(?:track|golf|tennis|volleyball|(?:foot|basket|base|soft)\s?ball|soccer|wrestling|swim(?:ming)?|bowling|lacrosse|hockey|cross\s+country|cheer(?:leading)?|gymnastics|powerlifting|rodeo|ffa|fccla|fbla|deca|hosa|uil|robotics|band|choir|orchestra|jv|varsity|sectionals?|regionals?|state\s+(?:finals|meet|tournament)|scholastic\s+bowl|quiz\s+bowl|field\s+trip)\b)' }
        @{ Kind = 'delayed_opening'; Pattern = 'delayed[\s-]+opening|late[\s-]+(?:start|arrival|opening)|delayed\s+start|\b(?:[1-3]|one|two|three)[\s-]*(?:hour|hr)s?[\s-]+(?:delay|late)|\b(?:30|45|60|90|120)[\s-]*min(?:ute)?s?[\s-]+(?:delay|late)' }
        @{ Kind = 'early_dismissal'; Pattern = 'early[\s-]+dismissal|early[\s-]+release|\b(?:minimum|abbreviated|shortened)\s+(?:school\s+)?days?\b|\bearly[\s-]+out\b|\bhalf[\s-]*days?\b|(?:\b1/2|\u00bd)[\s-]*day|\bnoon\s+(?:dismissal|release)\b|\bstudents?\s+(?:are\s+|will\s+be\s+)?dismissed\s*(?:@|at)\s*(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])|\b(?:dismiss|releas)\w*\s+(?:\w+\s+){0,3}early\b|\bschools?\s+(?:(?:is|are|will\s+be)\s+)?clos(?:e|es|ed|ing)\s+(?:early\b|at\s+(?:noon|1[0-2]|[1-3])(?!\d))|\bearly\s+closing\b|\b(?:1[0-2]|noon|1)(?::[0-5]\d)?\s*(?:[ap]\.?m\.?)?\s*(?:pm\s+)?(?:dismissal|release)\b|\b(?:dismiss(?:al|es|ed)?|release[ds]?)\s+at\s+(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])|\b(?:dismissal|release)\s*(?:[-:@]\s*)?(?:noon|1[0-2]:[0-5]\d|1:[0-5]\d)(?!\d)|\b(?:schools?|students?)\s+(?:(?:is|are|get|gets|let|lets)\s+)?out\s+early\b' }
        @{ Kind = 'single_session'; Pattern = 'single\s+session' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:(?:returns?|returning|resumes?|re-?opens?|back|first\s+day)\b[^,;(]*\b(?:after|from|following)|before)\s+(?:\w+\s+){0,2}(?:break|recess|vacation|holidays?)\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*(?:\b(?:break|recess|vacation)\s+(?:camps?|clubs?|programs?|reading|packets?|trips?|clinics?|practices?|duty|hours|bible|fitness)\b|\b(?:break|recess|vacation)\b(?!\s*(?:begins?|starts?|ends?)\b)(?:[^,;:(/]{0,25}?\b(?:concerts?|part(?:y|ies)|assembl(?:y|ies)|spirit|pajamas?|pj|sing\W?(?:a\W?long)?|tournaments?)|[^,;:(/\u2013-]{0,25}?\b(?:kick\W?off|homework|grades|meetings?|bash|celebrations?|dances?|rocks|requests?|deadline|carnival|movies?|bingo|social|fundraisers?|challenge|performances?|recitals?|luncheons?|breakfasts?|countdowns?|dress\w*|send\W?offs?|hats?|treats?|giveaways?|themes?|crafts?|contests?|raffle|drives?|workshops?|showcase|stor(?:y|ies)|projects?|assignments?|study|tutoring|intensives?))\b|\b(?:at|during|extra|longer|bonus)\s+recess\b|\brecess\s+(?:with|monitors?|volunteers?|duty|buddies|games?|coach)\b|\bbrain\s+breaks?\b|\bpre-?\s?(?:\w+\s+)?(?:break|recess|vacation)\b|\bbreak\s*danc|\bbreak\s+(?:the|a|an)\b|\b(?:indoor|outdoor|lunch|coffee)\s+(?:and\s+)?(?:break|recess)\b)' }
        @{ Kind = 'check'; Pattern = '^\W*(?:county\s+|state\s+)?fair\s+holiday\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\bstudent).*(?:\bholidays?\b.*\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b|\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b.*\bholidays?\b|\bhappy\s+holidays|\bholidays?\s+around\b)' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\b(?:spring|winter|fall|summer|thanksgiving|christmas|holidays?|easter|february|april|mid-?\s?winter|students?|district)\b).*\b(?:reward|pbis|incentive|popcorn|earned|earn|golden|glow|bubble|class|grade|party|positive|behavior|attendance|snack|principal''?s?|weather|water|bathroom|sensory|movement|coffee|study|commercial|lucky|big|structured|active|playworks|equipment)\b.*\b(?:recess|break|vacation)\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\b(?:dismiss\w*|release\w*|closed|closes|off|out|last\s+day)\b).*\b(?:break|recess|vacation)\b.*\b(?:food|meals?|box(?:es)?|child\s?care|day\s?care|sign\W?ups?|registration|turn\W?in|pick\W?up|chromebooks?|devices?|materials|report\s+cards?|go(?:es)?\s+home|sent\s+home|beach\s+day|fun\s+day|calendar|bags?|backpacks?|donations?|collection|orders?|library|books?|open\s+gym|practice|conditioning|weights|lessons?|tutorials?|academy|trip)\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\b(?:dismiss\w*|release\w*|closed|closes|off|out|last\s+day)\b).*\b(?:food|meals?|box(?:es)?|child\s?care|day\s?care|sign\W?ups?|registration|turn\W?in|pick\W?up|chromebooks?|devices?|report\s+cards?|go(?:es)?\s+home|sent\s+home|beach\s+day|fun\s+day|backpacks?|donations?|collection|orders?|open\s+gym|practice|conditioning)\b.*\b(?:break|recess|vacation)\b' }
        @{ Kind = 'break'; Pattern = '^(?=.*\b(?:recess|break|vacation)\b)(?!.*\b(?:boards?|varsity|jv|guides?|drives?|approv\w*|discuss\w*|pictures?|sports?|\w*ball|soccer|golf|track|tennis|wrestling|band|choir|clubs?|pto|pta|forms?|camps?|dismiss\w*)\b)(?:[a-z''.&]+\s+){0,2}?(?:[^a-z0-9]*(?:at|fair|not|in|session|on|off|out|for|of|and|the|a|to|thru|through|from|is|are|be|will|all|our|begins?|beginning|starts?|starting|ends?|ending|first|last|day|days|week|long|weekend|school|schools|district|districtwide|wide|division|campus|campuses|offices?|buildings?|closed|classes|students?|staff|teachers?|faculty|employees?|\d+|\d+(?:st|nd|rd|th)|jan\w*|feb\w*|mar(?:ch)?|apr\w*|may|june?|july?|aug\w*|sept?\w*|oct\w*|nov\w*|dec\w*|mon\w*|tues?\w*|wed\w*|thu\w*|fri\w*|spring|winter|fall|autumn|summer|mid|midwinter|thanksgiving|christmas|holidays?|easter|passover|new|years?|year''s|president''?s?|presidents''|good|memorial|labor|columbus|mlk|martin|luther|king|jr|birthday|teachers''|convention|student|semester|quarter|trimester|recess|break|vacation|observed|isd|cisd|usd|noon|dismissal|early|release|half|k|public|county|city|township|central|unified|independent)(?![a-z0-9]))+[^a-z0-9]*$|^(?=.*\b(?:recess|break|vacation)\b).*\b(?:no[\s-]+school|schools?\s+closed)\b' }
        @{ Kind = 'check'; Pattern = '\b(?:recess|break|vacation)\b' }
        @{ Kind = 'check'; Pattern = '\bno[\s-]+school\W+(?:for\s+)?(?:pre-?k|preschool|kinder\w*|grades?|(?:elementary|middle|high)\s+schools?|\d+(?:st|nd|rd|th)\s+grade)\b|\bno\s+(?:pre-?k|preschool|kindergarten)\b|\b(?:early\s+childhood|pre-?k|preschool|kindergarten)\b\W{0,3}no[\s-]+(?:school|classes)\b|\bhead\s+start\b.*\bno[\s-]+(?:school|classes)\b|\bno[\s-]+(?:school|classes)\b.*\bhead\s+start\b' }
        @{ Kind = 'closed'; Pattern = '\b(?:students?\s*(?:/|&|and|,)\s*(?:teacher|staff|faculty|employee)s?''?s?|(?:teacher|staff|faculty|employee)s?''?s?\s*(?:/|&|and|,)\s*students?)\s+holidays?\b(?=\s*(?:$|[-\u2013\u2014:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no[\s-]+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:staff|teachers?|faculty)\b.*\b(?:development|in-?service)\b.*\b(?:committee|meetings?)\b' }
        @{ Kind = 'check'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:staff\s+development|in-?service)\b(?!\s+days?\b).*\d:\d\d' }
        @{ Kind = 'event'; Pattern = '^\W*(?:adult|community|driver''?s?''?|night|evening|saturday|sunday|religious|summer)\s+(?:ed(?:ucation)?|school|classes)\b.{0,8}\bno[\s-]+(?:school|classes)\b' }
        @{ Kind = 'check'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:(?:before|after)\b.{0,20}\b(?:care|programs?|school)|ymca|child\s?care|day\s?care|latchkey|extended\s+(?:day|care))\b.*\bclosed\b' }
        @{ Kind = 'check'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\bschools?\b(?!\s+office)).*\boffices?\s*[-\u2013\u2014:]\s*closed\b' }
        @{ Kind = 'no_school_students'; Pattern = 'no[\s-]+school\s+for\s+students|students?\s+do\s+not\s+report|staff\s+(only|development|in-?service)|professional\s+development\s+day|\bno\s+students?\b|\b(?:student|pupil)[\s-]*free\s+day|\bnon-?\s*(?:student|instructional|attendance|school)\s+day|\bstudents?\s+(?:day\s+)?off\b(?![\s-]*(?:campus|site))|\bstudents?\s+holidays?\b(?=\s*(?:$|[-\u2013\u2014:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no[\s-]+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))|\b(?:teacher|staff|faculty|employee)s?''?s?\s+(?:only\s+)?(?:work\s*days?|planning\s+days?|prep(?:aration)?\s+days?|in-?service)\b|\bin-?service\s+days?\b|\b(?:schools?|classes|students?)\s+(?:(?:is|are|will\s+be)\s+)?not\s+in\s+(?:session|attendance|school)\b' }
        @{ Kind = 'event'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:library|libraries|registration|enrollment|applications?|store|shop|pool|gym|gymnasium|playground|field|track|courts?|stadium|parking|lot|cafeteria|kitchen|clinic|window|portal|survey|lottery|sign-?ups?|sales?|nominations?|voting|polls?|orders?|road|street|entrance|theater|auditorium|center|museum)\b.*\bclos(?:ed|es|ing)\b' }
        @{ Kind = 'check'; Pattern = '^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\bschools?\b).*\boffices?\s+(?:(?:is|are|will\s+be)\s+)?closed\b' }
        @{ Kind = 'closed'; Pattern = 'schools?(?:\s*(?:,|and|&|/)\s*(?:(?:all|district|administrative)\s+)*(?:offices?|buildings?|facilities))*\s+(?:(?:is|are|will\s+be)\s+)?clos(?:ed|ing|ure)|no[\s-]+(?:school|classes)\b|\b(?:schools?|classes)\s+(?:(?:is|are)\s+)?cancel+ed|(?:^|[-\u2013\u2014:,;(*!/&]\s*|\b(?:day|holiday|all|district(?:wide)?|buildings?|campus(?:es)?|elementary|middle|high|academy|is|are|be|friday|monday)\s+)closed\b|\bholidays?\b(?=\s*(?:$|[-\u2013\u2014:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no[\s-]+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))' }
        @{ Kind = 'last_day'; Pattern = '\blast\s+(?:student\s+)?day\s+(?:of\s+(?:the\s+)?(?:school|classes)|for\s+(?:all\s+)?students)\b|\bstudents?''?\s+last\s+day\b|\blast\s+student\s+day\b|\bschool\s+(?:year\s+)?ends\b(?!\s*(?:at|@))' }
        @{ Kind = 'first_day'; Pattern = 'first\s+day\s+(?:of\s+(?:school|classes)|for\s+(?:all\s+)?students)\b|\bschools?\s+opens?\s+for\s+(?:all\s+)?(?:students|the\s+(?:school\s+)?year)\b|\bfirst\s+(?:student\s+)?day\s+(?:of\s+the\s+school|of\s+school)\b|\bstudents?''?\s+first\s+day\b|\bfirst\s+student\s+day\b|\b(?:school|classes)\s+(?:year\s+)?(?:begins?|starts?)\b(?!\s+(?:at|late|after|early|on\s+time))|\b1st\s+(?:student\s+)?day\s+(?:of\s+(?:school|classes)|for\s+(?:all\s+)?students)\b|^\W*schools?\s+opens\W*$|\bopening\s+day\s+(?:for|of)\s+(?:all\s+)?(?:students|school)\b|^\W*(?:all\s+)?students?\s+report(?:\s+to\s+school)?\W*$' }
        @{ Kind = 'check'; Pattern = '^(?!.*\b(?:pictures?|photos?|test\w*|exams?|games?|meets?|field|retakes?|immuniz\w*|vaccin\w*|hearing|vision|assessments?|schools?\s+open|in\s+session|regular|full|staar|njsla|sbac|state|act|sat|psat)\b).*\bmake[\s-]*up\s+days?\b' }
        @{ Kind = 'check'; Pattern = '^(?!.*\bstudents?\b).*\b(?:teachers?|staff|faculty)\s+(?:only\s+)?(?:returns?|reports?|back)\b|\bholidays?\b|\bdismissal\b|\bclos(?:ed|ure)\b|\bday\s+off\b|\bp\.?d\.?\s+day\b|^\W*p\.?d\.?\W*$|\bprofessional\s+(?:development|learning)\b|\bin-?service\b|\bwork\s*days?\b|\b(?:records?|grading|planning|institute|comp(?:ensation)?|exchange|flex|furlough)\s+days?\b|\b(?:parent|teacher)\S*\s+conference\s+days?\b|\bnjea\b|\bteachers?''?\s+convention\b|\b(?:remote|virtual|distance|digital|asynchronous)[\s-]+(?:learning|instruction)[\s-]+days?\b|\b(?:remote|virtual|distance|asynchronous)\s+(?:learning|instruction|days?)\b|\bannual\s+leave\b|\b(?:s\.?i\.?p\.?|school\s+improvement)\s+(?:half\s+)?days?\b|\be-?learning\b|\bsuperintendent''?s?''?\s+conference\s+days?\b|\bact\s+80\b|\b(?:day|friday)\s+after\s+thanksgiving\s*$|\bintersession\b|\bprofessional\s+days?\b|\b(?:staff|teacher|faculty)\s+p\.?d\b|\b(?:cyber|flexible\s+instruction(?:al)?|f\.?i\.?d\.?|rating)\s+days?\b|\b(?:flexible|remote|cyber)\s+instruction\b|\bno\s+(?:pre-?k|k|\d+(?:st|nd|rd|th))\s+(?:grade\s+)?(?:classes|school)\b|(?:^|[-\u2013\u2014:]\s*)mardi\s+gras(?:\s+(?:day|holiday))?\s*$|\b(?:teachers?''?s?|county|regional)\s+institute\b|\b(?:a\.?m\.?i\.?|n\.?t\.?i\.?)\s+days?\b|^\W*(?:county\s+|state\s+)?fair\s+day\b|\b(?:mlk|m\.l\.k\.|martin\s+luther\s+king(?:,?\s+jr\.?)?|president''?s?''?|veterans?''?s?|labor|memorial|columbus)\s+day\s+observ\w+\b|\bstudents?\s+(?:do|will|are|should)\s+not\s+(?:attend|report|come|required)\b|\bstudents?\s+(?:are\s+)?dismissed\b|\bhalf[\s-]*day\s+sessions?\b' }
        @{ Kind = 'check'; Pattern = '\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\b.{0,25}\bmake[\s-]*up\b|\bmake[\s-]*up\b.{0,25}\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\b|\b(?:snow|weather|storm|hurricane|calamity)\s+days?\b(?!.*\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b)' }
        @{ Kind = 'check'; Pattern = '(?:^|[-\u2013\u2014:]\s*)(?:labor\s+day|columbus\s+day|indigenous\s+peoples?''?s?\s+day|veterans?''?s?\s+day|thanksgiving(?:\s+day)?|christmas(?:\s+(?:day|eve))?|new\s+year''?s?''?(?:\s+(?:day|eve))?|(?:(?:the\s+)?(?:rev(?:erend|\.)?\s+)?dr\.?\s+)?martin\s+luther\s+king(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|m\.?\s?l\.?\s?k(?:ing\b|\.?)(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|president''?s?''?\s+day|washington''?s\s+birthday|good\s+friday|easter\s+monday|memorial\s+day|juneteenth|independence\s+day|rosh\s+hashan?ah?|yom\s+kippur|eid(?:[\s-]+(?:al|ul)[\s-]+\w+)?|diwali|lunar\s+new\s+year|passover|election\s+day|c[e\u00e9]sar\s+ch[a\u00e1]vez\s+day|lincoln''?s\s+birthday|patriots''?\s+day|nevada\s+day|(?:casimir\s+)?pulaski\s+day)(?:\s*(?:/|&|and|-|\u2013)\s*(?:labor\s+day|columbus\s+day|indigenous\s+peoples?''?s?\s+day|veterans?''?s?\s+day|thanksgiving(?:\s+day)?|christmas(?:\s+(?:day|eve))?|new\s+year''?s?''?(?:\s+(?:day|eve))?|(?:(?:the\s+)?(?:rev(?:erend|\.)?\s+)?dr\.?\s+)?martin\s+luther\s+king(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|m\.?\s?l\.?\s?k(?:ing\b|\.?)(?:,?\s+jr\.?)?(?:''s)?(?:\s+(?:day|birthday))?|president''?s?''?\s+day|washington''?s\s+birthday|good\s+friday|easter\s+monday|memorial\s+day|juneteenth|independence\s+day|rosh\s+hashan?ah?|yom\s+kippur|eid(?:[\s-]+(?:al|ul)[\s-]+\w+)?|diwali|lunar\s+new\s+year|passover|election\s+day|c[e\u00e9]sar\s+ch[a\u00e1]vez\s+day|lincoln''?s\s+birthday|patriots''?\s+day|nevada\s+day|(?:casimir\s+)?pulaski\s+day))?(?:\s*\(?\s*observed\s*\)?)?\s*$' }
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
    $s = [regex]::Replace($s, '^\s*(MON|TUE|TUES|WED|THU|THUR|THURS|FRI|SAT|SUN)\s*[-\u2013]\s*', '', 'IgnoreCase')
    $s = [regex]::Replace($s, '^\s*\d{1,2}:\d{2}\s*(am|pm)\s*[-\u2013]\s*', '', 'IgnoreCase')
    return $s.Trim()
}
