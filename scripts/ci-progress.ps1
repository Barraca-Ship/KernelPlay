# KernelPlay CI progress bar.
# Polls the GitHub Actions run (via `gh`) and draws a progress bar with ETA for the macOS job.
# Step weights come from the durations of recent completed runs, so cores that are now cached
# make the bar jump ahead instead of stalling.
#
# Usage:  powershell -ExecutionPolicy Bypass -File scripts\ci-progress.ps1 [-RunId <id>] [-Interval 30] [-Once]
param(
    [string]$Repo = "Barraca-Ship/KernelPlay",
    [long]$RunId = 0,
    [int]$Interval = 30,
    [switch]$Once
)

$ErrorActionPreference = "Continue"

function Get-Run([long]$id) {
    # GitHub's API returns sporadic 502s; retry a few times before giving up.
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $raw = gh run view $id --repo $Repo --json status,conclusion,headSha,createdAt,jobs 2>$null
        if ($LASTEXITCODE -eq 0 -and $raw) { return ($raw | ConvertFrom-Json) }
        Start-Sleep -Seconds (5 * $attempt)
    }
    throw "No se pudo leer el run $id de GitHub."
}

function To-Utc($value) {
    ([datetime]$value).ToUniversalTime()
}

function Get-StepSeconds($step) {
    if ($step.startedAt -and $step.completedAt) {
        return ((To-Utc $step.completedAt) - (To-Utc $step.startedAt)).TotalSeconds
    }
    return 0
}

function Format-Span([double]$seconds) {
    if ($seconds -lt 0) { $seconds = 0 }
    $span = [timespan]::FromSeconds([math]::Round($seconds))
    if ($span.TotalHours -ge 1) { return $span.ToString("h\:mm\:ss") }
    return $span.ToString("mm\:ss")
}

function Select-MainJobs($jobs) {
    $mac = @($jobs | Where-Object { $_.name -like "*macOS*" })
    if ($mac.Count -gt 0) { return $mac }
    return @($jobs)
}

if ($RunId -eq 0) {
    $RunId = (gh run list --repo $Repo --limit 1 --json databaseId | ConvertFrom-Json)[0].databaseId
}

Write-Host "KernelPlay CI - run $RunId (https://github.com/$Repo/actions/runs/$RunId)"
Write-Host "Calculando tiempos de referencia de runs anteriores..."

# Reference duration per step name = longest duration seen in recent completed runs.
$reference = @{}
$past = gh run list --repo $Repo --limit 6 --status completed --json databaseId | ConvertFrom-Json
foreach ($p in $past) {
    if ($p.databaseId -eq $RunId) { continue }
    try { $old = Get-Run $p.databaseId } catch { continue }
    foreach ($job in (Select-MainJobs $old.jobs)) {
        foreach ($step in $job.steps) {
            $sec = Get-StepSeconds $step
            if (-not $reference.ContainsKey($step.name) -or $sec -gt $reference[$step.name]) {
                $reference[$step.name] = $sec
            }
        }
    }
}

$barWidth = 40
while ($true) {
    try { $run = Get-Run $RunId } catch { Write-Host "  (GitHub no responde, reintento en $Interval s)"; Start-Sleep -Seconds $Interval; continue }
    $now = (Get-Date).ToUniversalTime()
    $elapsed = ($now - (To-Utc $run.createdAt)).TotalSeconds

    $total = 0.0
    $done = 0.0
    $current = "en cola"
    $stepIndex = 0
    $stepCount = 0

    foreach ($job in (Select-MainJobs $run.jobs)) {
        foreach ($step in $job.steps) {
            $stepCount++
            $weight = 60.0
            if ($reference.ContainsKey($step.name)) { $weight = [math]::Max($reference[$step.name], 5.0) }
            $total += $weight

            if ($step.status -eq "completed") {
                $done += $weight
                $stepIndex++
            } elseif ($step.status -eq "in_progress") {
                $running = ($now - (To-Utc $step.startedAt)).TotalSeconds
                $done += [math]::Min($running, $weight * 0.95)
                $current = "$($step.name) ($(Format-Span $running))"
                $stepIndex++
            }
        }
    }

    $pct = 0
    if ($total -gt 0) { $pct = [math]::Floor(100 * $done / $total) }
    if ($run.status -eq "completed") { $pct = 100 }
    $filled = [math]::Floor($barWidth * $pct / 100)
    $bar = ("#" * $filled) + ("-" * ($barWidth - $filled))
    $remaining = Format-Span ($total - $done)

    $line = "[{0}] {1,3}% | paso {2}/{3} | transcurrido {4} | queda ~{5}" -f $bar, $pct, $stepIndex, $stepCount, (Format-Span $elapsed), $remaining
    Write-Host ""
    Write-Host $line
    Write-Host "  Ahora: $current"
    Write-Progress -Activity "KernelPlay CI run $RunId" -Status "$pct% - queda ~$remaining - $current" -PercentComplete $pct

    if ($run.status -eq "completed" -or $Once) { break }
    Start-Sleep -Seconds $Interval
}

Write-Progress -Activity "KernelPlay CI run $RunId" -Completed
if ($run.status -eq "completed") {
    Write-Host ""
    Write-Host "RESULTADO: $($run.conclusion)"
    foreach ($job in $run.jobs) {
        $failed = @($job.steps | Where-Object { $_.conclusion -eq "failure" } | ForEach-Object { $_.name })
        Write-Host ("  {0}: {1} {2}" -f $job.name, $job.conclusion, ($failed -join "; "))
    }
    [console]::Beep(880, 300)
}
