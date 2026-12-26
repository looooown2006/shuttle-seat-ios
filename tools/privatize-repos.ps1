param(
    [switch]$Apply,
    [switch]$MirrorForks
)

$ErrorActionPreference = 'Stop'

$privateRepos = @(
    'looooown2006/shuttle-seat-ios',
    'looooown2006/Plozz',
    'looooown2006/huawei-cloud-grow-daily',
    'looooown2006/agy-context-guard',
    'looooown2006/xiaodou-toolbox'
)

$forkMirrors = @(
    @{ Source = 'https://github.com/looooown2006/MuseLink.git'; Target = 'looooown2006/MuseLink-private' },
    @{ Source = 'https://github.com/looooown2006/agentreach.git'; Target = 'looooown2006/agentreach-private' }
)

if (-not $Apply) {
    Write-Output "[DRY-RUN] Would set visibility=private on:"
    $privateRepos | ForEach-Object { Write-Output "  gh repo edit $_ --visibility private --accept-visibility-change-consequences" }
    if ($MirrorForks) {
        Write-Output "[DRY-RUN] Would create private mirrors for active forks:"
        $forkMirrors | ForEach-Object { Write-Output "  $($_.Source) -> $($_.Target)" }
    }
    Write-Output "Run with -Apply after verifying 'gh auth status' succeeds."
    exit 0
}

foreach ($repo in $privateRepos) {
    Write-Output "Setting $repo -> private..."
    gh repo edit $repo --visibility private --accept-visibility-change-consequences
}

if ($MirrorForks) {
    $tmp = Join-Path $env:TEMP ("gh-mirror-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        foreach ($m in $forkMirrors) {
            $bare = Join-Path $tmp ($m.Target.Split('/')[1] + '.git')
            Write-Output "Mirroring $($m.Source) -> $($m.Target)..."
            gh repo create $m.Target --private
            git clone --bare $m.Source $bare
            git -C $bare push --mirror "https://github.com/$($m.Target).git"
        }
    } finally {
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
}
