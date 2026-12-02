param([string]$Git, [string]$Root, [string]$Out, [int]$Rounds = 6)
# Times `git worktree add` of nodejs/node v26.10.0 (51,849 files) with four policies, interleaved
# in a different order each round: today (checkout.workers=1), the PR's fixed default, the build's
# adaptive default, and the adaptive default with the Dev Drive rule forced on.
$ErrorActionPreference = 'Stop'
$env:GIT_CONFIG_NOSYSTEM = '1'
$env:GIT_CONFIG_GLOBAL = "$Root-empty-config"
$env:GIT_EXEC_PATH = Split-Path $Git
New-Item -ItemType File -Force $env:GIT_CONFIG_GLOBAL | Out-Null
New-Item -ItemType Directory -Force $Root | Out-Null
$repo = "$Root\node"
& $Git init -q $repo
& $Git -C $repo config core.autocrlf true
& $Git -C $repo config core.fscache true
& $Git -C $repo config core.longpaths true
# The benchmark build has no HTTPS helper, so fetch with the runner's own Git.
$sysGit = 'C:\Program Files\Git\cmd\git.exe'
Remove-Item env:GIT_EXEC_PATH
& $sysGit -C $repo fetch -q --depth 1 https://github.com/nodejs/node.git refs/tags/v26.10.0:refs/tags/v26.10.0
$env:GIT_EXEC_PATH = Split-Path $Git
if ($LASTEXITCODE) { throw 'fetch failed' }
$arms = [ordered]@{
  'today' = @{ opts = @('-c', 'checkout.workers=1'); env = @{} }
  'pr' = @{ opts = @('-c', 'checkout.workers=4', '-c', 'checkout.thresholdForParallelism=500'); env = @{} }
  'adaptive' = @{ opts = @(); env = @{} }
  'adaptive-dd' = @{ opts = @(); env = @{ GIT_TEST_CHECKOUT_DEV_DRIVE = '1' } }
}
'round,position,policy,seconds' | Set-Content $Out
$rng = [System.Random]::new(6469)
for ($r = 1; $r -le $Rounds; $r++) {
  $order = $arms.Keys | Sort-Object { $rng.Next() }
  $pos = 0
  foreach ($name in $order) {
    $pos++
    $wt = "$Root\wt"
    if (Test-Path $wt) { cmd /c rd /s /q $wt }
    & $Git -C $repo worktree prune
    foreach ($k in $arms[$name].env.Keys) { Set-Item "env:$k" $arms[$name].env[$k] }
    if ($r -eq 1) { $env:GIT_TRACE2_EVENT = "$Root\trace-$name.json" }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $Git -C $repo @($arms[$name].opts) worktree add -q --detach $wt v26.10.0
    $sw.Stop()
    if ($LASTEXITCODE) { throw "worktree add failed ($name)" }
    Remove-Item env:GIT_TRACE2_EVENT -ErrorAction Ignore
    foreach ($k in $arms[$name].env.Keys) { Remove-Item "env:$k" }
    if (& $Git -C $wt status --porcelain --untracked-files=no) { throw "dirty worktree ($name)" }
    "$r,$pos,$name,$($sw.Elapsed.TotalSeconds)" | Add-Content $Out
    Write-Host "round $r $name $([math]::Round($sw.Elapsed.TotalSeconds, 2)) s"
  }
}
Get-ChildItem "$Root\trace-*.json" | ForEach-Object {
  $ev = Get-Content $_ | ConvertFrom-Json
  $w = @($ev | Where-Object { $_.event -eq 'child_start' -and ($_.argv -join ' ') -match 'checkout--worker' }).Count
  $d = ($ev | Where-Object { $_.event -eq 'data' -and $_.key -like 'adaptive/*' } | ForEach-Object { "$($_.key)=$($_.value)" }) -join ' '
  "$($_.BaseName) workers=$w $d"
} | Tee-Object -FilePath (Join-Path (Split-Path $Out) 'node-decisions.txt')
