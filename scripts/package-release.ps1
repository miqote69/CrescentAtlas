param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [string]$Configuration = 'Release',

    [string]$OutputPath = 'CrescentAtlas.zip'
)

$ErrorActionPreference = 'Stop'
trap {
    [Console]::Error.WriteLine('Release packaging failed. The candidate ZIP was not accepted.')
    exit 1
}
$projectRoot = Split-Path -Parent $PSScriptRoot
$buildDirectory = Join-Path $projectRoot "bin\$Configuration"
$manifestPath = Join-Path $buildDirectory 'CrescentAtlas.json'
$assemblyPath = Join-Path $buildDirectory 'CrescentAtlas.dll'
$dependenciesPath = Join-Path $buildDirectory 'CrescentAtlas.deps.json'
$fateSpawnPath = Join-Path $buildDirectory 'CrescentAtlas.FateSpawn.wav'
$japanesePotAlertPath = Join-Path $buildDirectory 'CrescentAtlas.PotAlert.ja.wav'
$japanesePotAppearedPath = Join-Path $buildDirectory 'CrescentAtlas.PotAppeared.ja.wav'
$japanesePotOneMinutePath = Join-Path $buildDirectory 'CrescentAtlas.PotOneMinute.ja.wav'
$englishPotAlertPath = Join-Path $buildDirectory 'CrescentAtlas.PotAlert.en.wav'
$englishPotAppearedPath = Join-Path $buildDirectory 'CrescentAtlas.PotAppeared.en.wav'
$englishPotOneMinutePath = Join-Path $buildDirectory 'CrescentAtlas.PotOneMinute.en.wav'
$japaneseAfkFiveMinutePath = Join-Path $buildDirectory 'CrescentAtlas.AfkFiveMinute.ja.wav'
$japaneseAfkSevenMinutePath = Join-Path $buildDirectory 'CrescentAtlas.AfkSevenMinute.ja.wav'
$japaneseAfkNineMinutePath = Join-Path $buildDirectory 'CrescentAtlas.AfkNineMinute.ja.wav'
$englishAfkFiveMinutePath = Join-Path $buildDirectory 'CrescentAtlas.AfkFiveMinute.en.wav'
$englishAfkSevenMinutePath = Join-Path $buildDirectory 'CrescentAtlas.AfkSevenMinute.en.wav'
$englishAfkNineMinutePath = Join-Path $buildDirectory 'CrescentAtlas.AfkNineMinute.en.wav'

foreach ($requiredPath in @(
    $manifestPath,
    $assemblyPath,
    $dependenciesPath,
    $fateSpawnPath,
    $japanesePotAlertPath,
    $japanesePotAppearedPath,
    $japanesePotOneMinutePath,
    $englishPotAlertPath,
    $englishPotAppearedPath,
    $englishPotOneMinutePath,
    $japaneseAfkFiveMinutePath,
    $japaneseAfkSevenMinutePath,
    $japaneseAfkNineMinutePath,
    $englishAfkFiveMinutePath,
    $englishAfkSevenMinutePath,
    $englishAfkNineMinutePath
)) {
    if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
        throw 'Required build output is missing.'
    }
}

$resolvedOutput = [IO.Path]::GetFullPath((Join-Path $projectRoot $OutputPath))
if (-not $resolvedOutput.StartsWith(
        $projectRoot + [IO.Path]::DirectorySeparatorChar,
        [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Output path must stay inside the project directory.'
}

$requiredFiles = @(
    $assemblyPath,
    $dependenciesPath,
    $manifestPath,
    $fateSpawnPath,
    $japanesePotAlertPath,
    $japanesePotAppearedPath,
    $japanesePotOneMinutePath,
    $englishPotAlertPath,
    $englishPotAppearedPath,
    $englishPotOneMinutePath,
    $japaneseAfkFiveMinutePath,
    $japaneseAfkSevenMinutePath,
    $japaneseAfkNineMinutePath,
    $englishAfkFiveMinutePath,
    $englishAfkSevenMinutePath,
    $englishAfkNineMinutePath
)
$stagedZip = Join-Path (Split-Path -Parent $resolvedOutput) ".candidate-$([guid]::NewGuid().ToString('N')).zip"
try {
    Compress-Archive -LiteralPath $requiredFiles -DestinationPath $stagedZip
    $publicMetadata = @('README.md', 'CrescentAtlas.json', 'images/icon-v1.png', 'images/icon-v44.png') |
        ForEach-Object { Join-Path $projectRoot $_ }
    & (Join-Path $PSScriptRoot 'Test-ReleasePrivacy.ps1') -ZipPath $stagedZip -Version $Version -PublicMetadataPath $publicMetadata
    if ($LASTEXITCODE -ne 0) {
        throw 'Release package rejected by the privacy check.'
    }
    [IO.File]::Move($stagedZip, $resolvedOutput, $true)
}
finally {
    if ([IO.File]::Exists($stagedZip)) {
        [IO.File]::Delete($stagedZip)
    }
}

$hash = Get-FileHash -Algorithm SHA256 -LiteralPath $resolvedOutput
[pscustomobject]@{
    FileName = [IO.Path]::GetFileName($resolvedOutput)
    Version = "$Version.0"
    Bytes = (Get-Item -LiteralPath $resolvedOutput).Length
    Sha256 = $hash.Hash
}
