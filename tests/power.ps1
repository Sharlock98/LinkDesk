# This test never runs the setup script or calls Windows power functions.
$ErrorActionPreference = 'Stop'
$script = Get-Content -Raw (Join-Path $PSScriptRoot '../tools/LinkDeskPower.ps1')
$tokens = $null
$errors = $null
[void][Management.Automation.Language.Parser]::ParseInput($script, [ref]$tokens, [ref]$errors)
if ($errors) { throw $errors[0] }
$source = ($tokens | Where-Object Kind -eq HereStringLiteral).Value
Add-Type -TypeDefinition $source

# Exercise the production decision loop with a simulated session and clock.
$mock = @'
using System;
public static class Simulation {
    public static int[] States;
    public static int Index;
    public static double Seconds;
    public static string Result;

    static int State(int id) { return States[Math.Min(Index++, States.Length-1)]; }
    static void Wait(int ms) { Seconds += (double)ms/1000; }
    static bool SetSuspendState(bool h, bool force, bool disableWake) {
        if (force || disableWake) throw new Exception();
        Result = h ? "hibernate" : "sleep";
        return true;
    }
'@
$body = $source.Substring($source.IndexOf('    public static void Run'))
$body = $body.Replace('Process.GetCurrentProcess().SessionId','1').Replace('Stopwatch timer = Stopwatch.StartNew();','Seconds = 0;')
$body = $body.Replace('timer.Elapsed.TotalSeconds','Seconds').Replace('timer.Restart();','Seconds = 0;').Replace('Thread.Sleep','Wait')
Add-Type -TypeDefinition ($mock + [Environment]::NewLine + $body)
function Test-PowerCase([int[]]$States, [int]$Delay, [bool]$Hibernate, [string]$Expected) {
    [Simulation]::States = $States
    [Simulation]::Index = 0
    [Simulation]::Result = 'cancel'
    [Simulation]::Run($Delay, $Hibernate)
    if ([Simulation]::Result -ne $Expected) { throw "Unexpected result for $States / $Delay / $Hibernate" }
    if ($Expected -ne 'cancel' -and [Simulation]::Seconds -lt $Delay) { throw 'Power requested too early' }
}
Test-PowerCase @(0,0,4) 0 $false 'sleep'
Test-PowerCase @(4) 0 $true 'hibernate'
Test-PowerCase @(4) 300 $false 'sleep'
Test-PowerCase @(0) 0 $true 'cancel'
Test-PowerCase @(4,4,4,0,4) 300 $false 'cancel'
Test-PowerCase @(4,4,-1) 300 $false 'cancel'
Test-PowerCase @(-1) 0 $true 'cancel'
Test-PowerCase @(4) 10 $false 'cancel'
Write-Output 'PowerShell syntax, C# compilation and eight simulated power cases passed'
