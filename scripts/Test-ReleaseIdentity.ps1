param(
    [string]$Commit,
    [string]$Tag
)

$ErrorActionPreference = 'Stop'
$name = 'miqote69'
$email = '234570899+miqote69@users.noreply.github.com'
$expected = "$name <$email>"
$identityArgs = @('-c', "user.name=$name", '-c', "user.email=$email")

try {
    foreach ($identity in @('GIT_AUTHOR_IDENT', 'GIT_COMMITTER_IDENT')) {
        $resolved = git @identityArgs var $identity 2>$null
        if ($LASTEXITCODE -ne 0 -or $resolved -cnotmatch ('^' + [regex]::Escape($expected) + ' \d+ [+-]\d{4}$')) {
            throw 'Effective Git identity did not match the public release identity.'
        }
    }
    if ($Commit) {
        $metadata = @(git show -s --format='%an <%ae>%n%cn <%ce>' --end-of-options $Commit 2>$null)
        if ($LASTEXITCODE -ne 0 -or $metadata.Count -ne 2 -or
            @($metadata | Where-Object { $_ -cne $expected }).Count -ne 0) {
            throw 'Commit author or committer did not match the public release identity.'
        }
    }
    if ($Tag) {
        if (!$Commit -or $Tag -cnotmatch '^v\d+\.\d+\.\d+$') {
            throw 'A release tag requires the expected commit and a version tag.'
        }
        $ref = "refs/tags/$Tag"
        $tagger = git for-each-ref --count=1 --format='%(taggername) %(taggeremail)' $ref 2>$null
        $tagTarget = git rev-parse --verify "$ref^{commit}" 2>$null
        $commitTarget = git rev-parse --verify --end-of-options "$Commit^{commit}" 2>$null
        if ($LASTEXITCODE -ne 0 -or $tagger -cne $expected -or !$tagTarget -or $tagTarget -cne $commitTarget) {
            throw 'Annotated tag identity or target did not match the release commit.'
        }
    }
}
catch {
    # Only fixed messages are public. An exception from Git may contain a host path.
    [Console]::Error.WriteLine('Release Git identity FAIL. Check the effective or recorded author, committer and tagger.')
    exit 1
}

Write-Output 'Release Git identity PASS.'
exit 0
