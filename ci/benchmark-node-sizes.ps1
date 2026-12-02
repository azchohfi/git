param([string]$Git, [string]$Root, [string]$Out, [int]$Rounds = 5)
# Times real nodejs/node checkouts of different sizes with five policies, interleaved in a
# different order each round: today (checkout.workers=1), the PR's fixed default, the build's
# adaptive default, and "switch after N writes whatever their speed" for N = 500 and 2000
# (the Dev Drive rule forced on, with its probe length overridden).
$ErrorActionPreference = 'Stop'
$env:GIT_CONFIG_NOSYSTEM = '1'
$env:GIT_CONFIG_GLOBAL = "$Root-empty-config"
New-Item -ItemType File -Force $env:GIT_CONFIG_GLOBAL | Out-Null
New-Item -ItemType Directory -Force $Root | Out-Null
$repo = "$Root\node"
$sysGit = 'C:\Program Files\Git\cmd\git.exe'
& $sysGit init -q $repo
foreach ($kv in @('core.autocrlf=true', 'core.fscache=true', 'core.longpaths=true', 'gc.auto=0')) {
  $k, $v = $kv -split '=', 2; & $sysGit -C $repo config $k $v
}
$tags = 'v26.0.0', 'v26.5.0', 'v26.7.0', 'v26.8.0', 'v26.8.2', 'v26.9.0', 'v26.10.0'
& $sysGit -C $repo fetch -q --depth 1 https://github.com/nodejs/node.git ($tags | ForEach-Object { "refs/tags/${_}:refs/tags/$_" })
if ($LASTEXITCODE) { throw 'fetch failed' }
$env:GIT_EXEC_PATH = Split-Path $Git
& $Git -C $repo -c checkout.workers=1 checkout -q -f --detach v26.0.0
$workflows = [ordered]@{
  'switch-781' = @('v26.9.0', 'v26.10.0')
  'switch-1029' = @('v26.7.0', 'v26.8.0')
  'switch-2250' = @('v26.8.2', 'v26.9.0')
  'switch-5236' = @('v26.0.0', 'v26.5.0')
  'switch-9638' = @('v26.0.0', 'v26.10.0')
  'worktree-51849' = $null
}
$arms = [ordered]@{
  'today' = @{ opts = @('-c', 'checkout.workers=1'); env = @{} }
  'pr' = @{ opts = @('-c', 'checkout.workers=4', '-c', 'checkout.thresholdForParallelism=500'); env = @{} }
  'adaptive' = @{ opts = @(); env = @{} }
  'after-500' = @{ opts = @(); env = @{ GIT_TEST_CHECKOUT_DEV_DRIVE = '1'; GIT_TEST_CHECKOUT_DEV_DRIVE_PROBE = '500' } }
  'after-2000' = @{ opts = @(); env = @{ GIT_TEST_CHECKOUT_DEV_DRIVE = '1'; GIT_TEST_CHECKOUT_DEV_DRIVE_PROBE = '2000' } }
}
'round,workflow,position,policy,seconds' | Set-Content $Out
$decisions = Join-Path (Split-Path $Out) 'node-decisions.txt'
Set-Content $decisions ''
$rng = [System.Random]::new(6469)
for ($r = 1; $r -le $Rounds; $r++) {
  foreach ($wf in $workflows.Keys) {
    $order = $arms.Keys | Sort-Object { $rng.Next() }
    $pos = 0
    foreach ($name in $order) {
      $pos++
      $wt = "$Root\wt"
      if ($workflows[$wf]) {
        & $Git -C $repo -c checkout.workers=1 checkout -q -f --detach $workflows[$wf][0]
        $argv = @('-C', $repo) + $arms[$name].opts + @('checkout', '-q', '--detach', $workflows[$wf][1])
        $check = $repo
      } else {
        if (Test-Path $wt) { cmd /c rd /s /q $wt }
        & $Git -C $repo worktree prune
        $argv = @('-C', $repo) + $arms[$name].opts + @('worktree', 'add', '-q', '--detach', $wt, 'v26.10.0')
        $check = $wt
      }
      foreach ($k in $arms[$name].env.Keys) { Set-Item "env:$k" $arms[$name].env[$k] }
      $trace = "$Root\trace.json"
      if ($r -eq 1) { Remove-Item $trace -ErrorAction Ignore; $env:GIT_TRACE2_EVENT = $trace }
      $sw = [Diagnostics.Stopwatch]::StartNew()
      & $Git @argv
      $sw.Stop()
      if ($LASTEXITCODE) { throw "$wf failed ($name)" }
      Remove-Item env:GIT_TRACE2_EVENT -ErrorAction Ignore
      foreach ($k in $arms[$name].env.Keys) { Remove-Item "env:$k" }
      if (& $Git -C $check status --porcelain --untracked-files=no) { throw "dirty after $wf ($name)" }
      "$r,$wf,$pos,$name,$($sw.Elapsed.TotalSeconds)" | Add-Content $Out
      if ($r -eq 1) {
        $ev = Get-Content $trace | ConvertFrom-Json
        $w = @($ev | Where-Object { $_.event -eq 'child_start' -and ($_.argv -join ' ') -match 'checkout--worker' }).Count
        $d = ($ev | Where-Object { $_.event -eq 'data' -and $_.key -like 'adaptive/*' } | ForEach-Object { "$($_.key)=$($_.value)" }) -join ' '
        "$wf $name workers=$w $d" | Add-Content $decisions
      }
      Write-Host "round $r $wf $name $([math]::Round($sw.Elapsed.TotalSeconds, 2)) s"
    }
  }
}
