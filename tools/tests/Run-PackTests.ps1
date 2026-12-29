<#
.SYNOPSIS
    Checks how the monthly update puts a calendar together.

.DESCRIPTION
    The district's feed leaves days out, and drops each day once it has
    passed. The printed calendar and last month's file fill the gaps. These
    cases are the ways that has gone wrong: a feed with one day of a five-day
    break, and an evening event with "open" in its name.

    Exit code 0 = all passed, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = Split-Path -Parent $Here
. "$Root\ingest\lib\Pack.ps1"
. "$Root\engine\Answer-Query.ps1"

$pass = 0; $fail = 0
function Same {
    param([string] $Name, $Got, [string] $Want)
    $g = @($Got) -join '; '
    if ($g -eq $Want) { $script:pass++; return }
    $script:fail++
    Write-Host "FAIL  $Name`n      want: $Want`n      got:  $g" -ForegroundColor Red
}
function E {
    param([string] $Title, [string] $Kind, [string] $Date, [string] $End = $Date, [string[]] $Ids = @())
    return @{ date = $Date; endDate = $End; title = $Title; rawTitle = $Title; kind = $Kind; scope = $(if ($Ids.Count) { 'school' } else { 'district' }); schoolIds = $Ids }
}
$schools = @(@{ id = 'a'; name = 'A'; level = 'elementary' }, @{ id = 'b'; name = 'B'; level = 'elementary' }, @{ id = 'h'; name = 'H'; level = 'high' })
$today = [datetime]'2026-12-26'
function Missing {
    param([object[]] $Days, [object[]] $Feed)
    $c = @{ from = '2026-09-01'; until = '2027-06-30'; source = 'x'; days = $Days }
    return @(Get-MissingCalendarDays -Corrections $c -Calendar $Feed -Schools $schools -Today $today |
             ForEach-Object { ('{0}/{1} {2} {3}' -f $_.date, $_.endDate, $_.kind, ($_.schoolIds -join ',')).Trim() })
}
$spring = @{ date = '2027-03-22'; endDate = '2027-03-26'; kind = 'break'; title = 'Spring Recess' }
$eid = @{ date = '2027-03-10'; kind = 'closed'; title = 'EID, Schools Closed' }

Same 'a feed with nothing' (Missing @($spring) @()) '2027-03-22/2027-03-26 break'
Same 'a feed with the first day of a break' (Missing @($spring) @(E 'Spring Recess' 'break' '2027-03-22')) '2027-03-23/2027-03-26 break'
Same 'a feed with the middle of a break' (Missing @($spring) @(E 'Spring Recess' 'break' '2027-03-24')) '2027-03-22/2027-03-23 break; 2027-03-25/2027-03-26 break'
Same 'a feed with all of it' (Missing @($spring) @(E 'Spring Recess' 'break' '2027-03-22' '2027-03-26')) ''
Same 'a feed with all of it, a day at a time' (Missing @($spring) @(22..26 | ForEach-Object { E 'No School' 'closed' "2027-03-$_" })) ''
Same 'a weekend inside a break' (Missing @(@{ date = '2026-12-24'; endDate = '2027-01-01'; kind = 'break'; title = 'Winter Break' }) @(E 'Winter Break' 'break' '2026-12-24' '2026-12-31')) '2027-01-01/2027-01-01 break'
foreach ($t in @('Evening Open House', 'School Open House', 'Kindergarten Open Enrollment', 'Open Gym at the High School', 'Full Day Kindergarten Registration', 'Schools Open House Night',
                'Board of Education in session 7 PM', 'Full Day Staff Training', 'Middle School open to visitors', 'High School Open', 'Schools Open if no snow days are used',
                'School library open', 'Regular Day Care Hours', 'Schools open to the public for tours', 'Full Day of Learning for Staff',
                'Adult Education Classes Resume', 'ESL Classes Resume', 'Community Education Classes in Session', 'Private Schools in Session',
                'Schools open today as polling places', 'AP Exam - Full Day', 'Field Trip - Full Day', 'Before-Care: Regular School Day')) {
    Same "'$t' does not open the schools" (Missing @($eid) @(E $t 'event' '2027-03-10')) '2027-03-10/2027-03-10 closed'
}
foreach ($t in @('Schools Open', 'Make-Up Day - Schools are Open', 'School in Session', 'Regular School Day', 'Full Day', 'Districtwide: Schools Open',
                'Make-Up Day - School in Session', 'Schools will be open for students', 'Classes Resume', 'Normal School Day for Students',
                'Schools Open Today', 'Make-Up Day - Full Day', 'All Schools Open - Regular Day')) {
    Same "'$t' does" (Missing @($eid) @(E $t 'event' '2027-03-10')) ''
}
Same 'open for one day of a break' (Missing @($spring) @(E 'Schools Open' 'event' '2027-03-26')) '2027-03-22/2027-03-25 break'
Same 'the feed makes it a half day' (Missing @($eid) @(E 'Early Dismissal' 'early_dismissal' '2027-03-10')) ''
Same 'one school says so' (Missing @($eid) @(E 'Schools Open' 'event' '2027-03-10' '2027-03-10' @('a'))) '2027-03-10/2027-03-10 closed'
$conf = @{ date = '2027-03-04'; kind = 'single_session'; title = 'Conferences'; levels = @('elementary') }
Same 'half days for one level' (Missing @($conf) @()) '2027-03-04/2027-03-04 single_session a,b'
Same 'half days one school lists itself' (Missing @($conf) @(E 'Single Session' 'single_session' '2027-03-04' '2027-03-04' @('b'))) '2027-03-04/2027-03-04 single_session a'
$last = @{ date = '2027-06-16'; kind = 'last_day'; title = 'Last Day of School' }
Same 'the last day has moved' (Missing @($last) @(E 'Last Day of School' 'last_day' '2027-06-18')) ''
$early = @{ date = '2027-06-14'; endDate = '2027-06-16'; kind = 'early_dismissal'; title = 'Early Dismissal' }
Same 'the half days before it, when it has not moved' (Missing @($early, $last) @(E 'Last Day of School' 'last_day' '2027-06-16')) '2027-06-14/2027-06-16 early_dismissal'
Same 'the half days before it, when it is later' (Missing @($early, $last) @(E 'Last Day of School' 'last_day' '2027-06-18')) '2027-06-14/2027-06-18 check'
Same 'and when it is earlier' (Missing @($early, $last) @(E 'Last Day of School' 'last_day' '2027-06-11')) ''
Same 'the last day for seniors' (Missing @($last) @(E 'Last Day of School for Seniors' 'last_day' '2027-06-10')) '2027-06-16/2027-06-16 last_day'

# A day the feed had last month and has dropped may have been taken back. More
# than two at once, or part of a break, is a feed half read.
$rest = @((E 'MLK' 'closed' '2027-01-18'), (E 'Memorial Day' 'closed' '2027-05-31'))
$whole = E 'Spring Recess' 'break' '2027-03-22' '2027-03-26'; $eidWas = E 'EID' 'closed' '2027-03-10'
function Dropped { param($Days, $Cal, $Was) return @(Get-MissingCalendarDays -Corrections @{ from = '2026-09-01'; until = '2027-06-30'; days = $Days } -Calendar $Cal -Schools @() -Today $today -Was $Was) }
Same 'one the feed listed and dropped' (Dropped @($eid) $rest @($rest + $eidWas) | ForEach-Object { '{0} {1} {2}' -f $_.date, $_.kind, $_['dropped'] }) '2027-03-10 check True'
$still = E 'EID' 'check' '2027-03-10'; $still['printed'] = $true; $still['dropped'] = $true
Same 'and the month after' (Dropped @($eid) $rest @($rest + $still) | ForEach-Object { $_.kind }) 'check'
Same 'one the feed never listed' (Dropped @($eid) $rest $rest | ForEach-Object { $_.kind }) 'closed'
Same 'most of a break gone from the feed' (Dropped @($spring) @($rest + (E 'Spring Recess' 'break' '2027-03-22')) @($rest + $whole) | ForEach-Object { '{0}/{1} {2}' -f $_.date, $_.endDate, $_.kind }) '2027-03-23/2027-03-26 break'
foreach ($left in @('2027-03-23/2027-03-26', '2027-03-24/2027-03-26', '2027-03-22/2027-03-25')) {
    $s, $e = $left -split '/'
    $short = @((E 'EID' 'closed' '2027-03-10'), (E 'Spring Recess' 'break' $s $e))
    $first = Dropped @($eid, $spring) $short @($eidWas, $whole)
    Same "a break cut to $left" ($first | ForEach-Object { '{0} {1}' -f $_.kind, $_['dropped'] }) 'check True'
    Same "and a month later" (Dropped @($eid, $spring) $short @($short + $first) | ForEach-Object { '{0} {1}' -f $_.kind, $_['dropped'] }) 'check True'
}
Same 'a break the feed never had all of' (Dropped @($spring) @(E 'Spring Recess' 'break' '2027-03-23' '2027-03-26') @(E 'Spring Recess' 'break' '2027-03-23' '2027-03-26') | ForEach-Object { $_.kind }) 'break'
Same 'everything gone at once' (Dropped @($eid) @() @($rest + $eidWas) | ForEach-Object { $_.kind }) 'closed'

$was = @((E 'Snow Day' 'closed' '2026-12-14'), (E 'Assembly' 'event' '2026-12-15'), (E 'Half Day' 'early_dismissal' '2026-12-16' '2026-12-16' @('a')),
         (E 'Old Year' 'closed' '2026-05-25'), (E 'Taken Back' 'closed' '2027-02-12'), (E 'Training' 'closed' '2027-02-19' '2027-02-19' @('b')), (E 'Fair' 'event' '2027-02-20' '2027-02-20' @('a')))
$printed = E 'Printed' 'closed' '2026-12-17'; $printed['printed'] = $true
Same 'kept from last month' (@(Get-CarriedDays -Was ($was + $printed) -Calendar @(E 'MLK' 'closed' '2027-01-18') -Unread @('b') -Today $today) | ForEach-Object { $_.title }) 'Snow Day; Half Day; Training'
Same 'not twice' (@(Get-CarriedDays -Was $was -Calendar $was -Unread @('b') -Today $today) | ForEach-Object { $_.title }) ''

$winter = E 'Winter Break' 'break' '2026-12-24' '2027-01-01'
Same 'a break that is under way' (@(Get-CarriedDays -Was @($winter) -Calendar @(E 'MLK' 'closed' '2027-01-18') -Unread @() -Today $today) | ForEach-Object { $_.title }) 'Winter Break'
Same 'and one taken back, by a feed that lists what is past' (@(Get-CarriedDays -Was @($winter) -Calendar @((E 'Board Meeting' 'event' '2026-12-15'), (E 'MLK' 'closed' '2027-01-18')) -Unread @() -Today $today) | ForEach-Object { $_.title }) ''

. "$Root\ingest\lib\Calendar.ps1"
function Ics {
    param([string] $From, [string] $To)
    $e = @(Get-IcsEvents -Ics "BEGIN:VCALENDAR`r`nBEGIN:VEVENT`r`nUID:1`r`nSUMMARY:X`r`nDTSTART:$From`r`nDTEND:$To`r`nEND:VEVENT`r`nEND:VCALENDAR`r`n")[0]
    return '{0:yyyy-MM-dd}/{1:yyyy-MM-dd}' -f $e.Start, $e.End
}
Same 'midnight to midnight is one day' (Ics '20270118T000000' '20270119T000000') '2027-01-18/2027-01-18'
Same 'and in UTC' (Ics '20270118T050000Z' '20270119T050000Z') '2027-01-18/2027-01-18'
Same 'an evening is the evening it is in the district' (Ics '20270126T010000Z' '20270126T020000Z') '2027-01-25/2027-01-25'

# Windows PowerShell's own Sort-Object gives equals back in any order, and the
# first winter break of three on the same day was a different school's there.
$ties = @(1..60 | ForEach-Object { [pscustomobject]@{ Day = '2026-12-{0:00}' -f (24 - $_ % 3); N = $_ } })
$want = @(foreach ($r in 2, 1, 0) { 1..60 | Where-Object { $_ % 3 -eq $r } })
Same 'equals stay in the order they came in' (@($ties | Sort-Stable { $_.Day }).N -join ',') ($want -join ',')
Same 'by name' (@($ties | Sort-Stable Day).N -join ',') ($want -join ',')
Same 'and downwards' (@($ties | Sort-Stable Day -Descending).N -join ',') (@(foreach ($r in 0, 1, 2) { 1..60 | Where-Object { $_ % 3 -eq $r } }) -join ',')
Same 'by two things' (@($ties | Sort-Stable @{ Expression = 'Day'; Descending = $true }, @{ Expression = { $_.N % 2 } }).N[0..2] -join ',') '6,12,18'

Write-Host "=== calendar merging: $pass passed, $fail failed ==="
if ($fail) { exit 1 }
