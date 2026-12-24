<#
.SYNOPSIS
Build Frigate for Intel Panther Lake from the pinned upstream release.

.DESCRIPTION
Clones Frigate at the tag in upstream.env into work/, refuses anything but the
pinned commit, applies patches/ with git am (one commit per patch), copies
overlay/ on top and builds the image into the local image store. build.sh does the
same on Linux.

Builds with podman; set $env:CONTAINER_ENGINE = 'docker' to use Docker.

.EXAMPLE
./build.ps1

.EXAMPLE
./build.ps1 -Prepare

.EXAMPLE
./build.ps1 -Tag ghcr.io/sterion/frigate-npu:test -Push
#>
#Requires -Version 7.4
[CmdletBinding()]
param(
  # Stop once work/ holds the patched tree, without building.
  [switch]$Prepare,
  # Version Frigate reports; defaults to <frigate version>-npu-<commit>.
  [string]$Version,
  [string[]]$Tag = @('frigate-npu:local'),
  # Image labels as KEY=VALUE.
  [string[]]$Label = @(),
  [switch]$Push
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$engine = $env:CONTAINER_ENGINE ? $env:CONTAINER_ENGINE : 'podman'
$buildArgs = switch ($engine) {
  # Podman's default OCI format has no HEALTHCHECK, and it builds one stage at a time
  'podman' { 'build', '--format', 'docker', '--jobs', '4' }
  'docker' { 'buildx', 'build', '--load' }
  default { throw "CONTAINER_ENGINE is '$engine', expected podman or docker" }
}

$root = $PSScriptRoot
$work = Join-Path $root 'work'
$marker = Join-Path $work '.git/frigate-npu-prepared'

$pin = @{}
foreach ($line in Get-Content (Join-Path $root 'upstream.env')) {
  if ($line -match '^(\w+)=(.*)$') { $pin[$Matches[1]] = $Matches[2] }
}

# work/ is regenerated on every run; refuse to throw away patch work that was
# not exported to patches/ yet.
if (Test-Path (Join-Path $work '.git')) {
  $prepared = (Test-Path $marker) ? (Get-Content $marker) : ''
  $head = git -C $work rev-parse HEAD
  $PSNativeCommandUseErrorActionPreference = $false
  git -C $work diff --quiet HEAD
  $clean = $LASTEXITCODE -eq 0
  $PSNativeCommandUseErrorActionPreference = $true
  if (-not $clean -or $head -ne $prepared) {
    throw "work/ has changes that are not in patches/. Export them with git format-patch, or delete work/."
  }
}
if (Test-Path $work) { Remove-Item -Recurse -Force $work }

git -c core.autocrlf=false -c advice.detachedHead=false clone --quiet --depth 1 --branch $pin.FRIGATE_TAG https://github.com/blakeblackshear/frigate.git $work
git -C $work config core.autocrlf false
$head = git -C $work rev-parse HEAD
if ($head -ne $pin.FRIGATE_COMMIT) {
  throw "$($pin.FRIGATE_TAG) is $head, expected $($pin.FRIGATE_COMMIT). Review the upstream change before moving the pin."
}

$patches = (Get-ChildItem (Join-Path $root 'patches/*.patch') | Sort-Object Name).FullName
git -C $work -c user.name=frigate-npu -c user.email=frigate-npu@localhost am --quiet @patches
git -C $work rev-parse HEAD | Set-Content $marker

Copy-Item -Path (Join-Path $root 'overlay/*') -Destination $work -Recurse -Force

$PSNativeCommandUseErrorActionPreference = $false
$short = (git -C $root rev-parse --short HEAD 2>$null) ?? 'dev'
$PSNativeCommandUseErrorActionPreference = $true
if (-not $Version) { $Version = "$($pin.FRIGATE_TAG.TrimStart('v'))-npu-$short" }
[IO.File]::WriteAllText((Join-Path $work 'frigate/version.py'), "VERSION = `"$Version`"`n")
[IO.File]::WriteAllText((Join-Path $work 'web/.env'), "VITE_GIT_COMMIT_HASH=$short`n")
Write-Host "work/ prepared: Frigate $Version"

if ($Prepare) { return }

$tagArgs = $Tag | ForEach-Object { '--tag', $_ }
$labelArgs = $Label | ForEach-Object { '--label', $_ }
if ($engine -eq 'podman') {
  # Podman's Windows client sends every file as rw-rw-rw-, so the context goes to the
  # machine as a tar with the modes git holds and is built there.
  $overlay = Join-Path $root 'overlay'
  $added = @(Get-ChildItem $overlay -Recurse -File | ForEach-Object { [IO.Path]::GetRelativePath($overlay, $_.FullName).Replace('\', '/') })
  $executable = @(git -C $overlay ls-files --stage | Where-Object { $_ -like '100755 *' } | ForEach-Object { $_.Split("`t")[1] })
  $env:GIT_INDEX_FILE = Join-Path $work '.git/frigate-npu-context'
  try {
    git -C $work read-tree HEAD
    git -C $work add --force frigate/version.py web/.env @added
    git -C $work update-index --chmod=+x @executable
    $tree = git -C $work write-tree
  } finally {
    Remove-Item Env:GIT_INDEX_FILE
  }
  # A fixed mtime keeps unchanged layers cached between builds
  $mtime = git -C $work show -s --format=%cI $pin.FRIGATE_COMMIT
  $options = @($buildArgs) + $tagArgs + $labelArgs | ForEach-Object { "'" + $_.Replace("'", "'\''") + "'" }
  $command = 'set -e; dir=$(mktemp -d -p /var/tmp); trap ''rm -rf "$dir"'' EXIT; tar -xp -C "$dir"; ' +
    "podman $options --file `"`$dir/docker/main/Dockerfile`" --target frigate `"`$dir`""
  git -C $work -c tar.umask=022 archive --format=tar "--mtime=$mtime" $tree | podman machine ssh $command
} else {
  docker @buildArgs --file (Join-Path $work 'docker/main/Dockerfile') --target frigate @tagArgs @labelArgs $work
}
if ($Push) { $Tag | ForEach-Object { & $engine push $_ } }
