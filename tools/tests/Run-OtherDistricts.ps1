<#
.SYNOPSIS
    Runs tests/other-districts.json against the reference answer engine.

.DESCRIPTION
    The questions in questions.jsonl are all about the one district collected
    in full. These are about the others: a district that publishes only board
    meetings, one where each school keeps its own list of days off, one whose
    summer has meetings in it. Each case gives a day and what sort of day it
    should be, or a question and what the answer must and must not say.

    The 'feeds' half of the file is about reading a district's calendars on a
    phone, which this engine does not do; the website and the iPhone run it.

    Exit code 0 = all passed, 1 = at least one failure.
#>
[CmdletBinding()]
param([string] $Cases, [string] $Rules)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = Split-Path -Parent $Here
. "$Root\engine\Answer-Query.ps1"
if (-not $Cases) { $Cases = Join-Path $Here 'other-districts.json' }
if (-not $Rules) { $Rules = Join-Path $Root 'ingest\rules\intents.json' }
$all = Import-KnowledgePack -Path $Cases
$rulesObj = Import-Rules -Path $Rules

$pass = 0; $fail = 0
foreach ($d in (DA $all 'districts')) {
    $pack = D $d 'pack'
    foreach ($c in (DA $d 'cases')) {
        $errs = @(); $day = [string](D $c 'day'); $sid = [string](D $c 'school')
        try {
            if ($day) {
                $school = DA $pack 'schools' | Where-Object { [string](D $_ 'id') -eq $sid } | Select-Object -First 1
                $got = (Get-DayKind -Pack $pack -Date (Parse-PackDate $day) -School $school).Kind
                if ($got -ne [string](D $c 'want')) { $errs += "want $(D $c 'want'), got $got" }
            } else {
                $t = [string](Invoke-Query -Pack $pack -Rules $rulesObj -Query ([string](D $c 'q')) `
                              -Today (Parse-PackDate ([string](D $c 'today'))) -DefaultSchoolId $sid).answer
                foreach ($n in (DA $c 'contains')) { if ($t.IndexOf([string]$n, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $errs += "missing: '$n'" } }
                foreach ($n in (DA $c 'notContains')) { if ($t.IndexOf([string]$n, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $errs += "should not contain: '$n'" } }
                if ($errs.Count) { $errs += $t }
            }
        } catch { $errs += "THREW: $($_.Exception.Message)" }
        if (-not $errs.Count) { $pass++; continue }
        $fail++
        Write-Host ("FAIL  {0}: {1}{2}{3}" -f (D $d 'name'), $day, (D $c 'q'), $(if ($sid) { " at $sid" } else { '' })) -ForegroundColor Red
        foreach ($e in $errs) { Write-Host "      $e" -ForegroundColor Yellow }
    }
}
Write-Host "=== other districts: $pass passed, $fail failed ==="
if ($fail) { exit 1 }
