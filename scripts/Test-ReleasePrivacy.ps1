param(
    [Parameter(Mandatory)][string]$ZipPath,
    [Parameter(Mandatory)][string]$Version,
    [string]$ExpectedSha256,
    [string[]]$PrivateIdentifiers = @(),
    [string[]]$PublicMetadataPath = @()
)

# This gate reads untrusted data. Never include a match, input path or exception in its output.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$failure = 'input'

function Reject([string]$category) {
    $script:failure = $category
    throw 'Release check failed'
}

function Test-Text([string]$value, [switch]$Binary) {
    foreach ($literal in $identifiers) {
        if ($value.Contains($literal, [StringComparison]::OrdinalIgnoreCase)) { Reject 'private-identifier' }
    }
    foreach ($category in $patterns.Keys) {
        if ($patterns[$category].IsMatch($value)) { Reject $category }
    }
    # Short path prefixes also occur by chance in PCM. Check these on decoded text.
    if (!$Binary -and $value -match '[a-z]:[\\/](?![\\/])|\\\\[\w.-]+\\|(?<!:)//[\w.-]+/') {
        Reject 'local-path'
    }
}

function Test-Bytes([byte[]]$bytes) {
    Test-Text ([Text.Encoding]::UTF8.GetString($bytes)) -Binary
    # A string in a binary blob may start on either byte boundary.
    foreach ($encoding in [Text.Encoding]::Unicode, [Text.Encoding]::BigEndianUnicode) {
        foreach ($offset in 0, 1) {
            if ($bytes.Length -gt $offset) {
                Test-Text ($encoding.GetString($bytes, $offset, $bytes.Length - $offset)) -Binary
            }
        }
    }
}

function Test-JsonValue([Text.Json.JsonElement]$element) {
    switch ($element.ValueKind) {
        'Object' {
            $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($property in $element.EnumerateObject()) {
                if (!$names.Add($property.Name)) { Reject 'duplicate-json-key' }
                Test-Text $property.Name
                Test-JsonValue $property.Value
            }
        }
        'Array'  { foreach ($item in $element.EnumerateArray()) { Test-JsonValue $item } }
        'String' { Test-Text $element.GetString() }
    }
}

function Read-Json([byte[]]$bytes) {
    $json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimStart([char]0xfeff)
    $document = [Text.Json.JsonDocument]::Parse($json, [Text.Json.JsonDocumentOptions]::new())
    try {
        Test-JsonValue $document.RootElement
        return $document.RootElement.Clone()
    } finally { $document.Dispose() }
}

function Test-Wave([byte[]]$bytes) {
    # All 13 shipped sounds are plain PCM with just fmt (16 bytes) and data.
    # Reject additional metadata chunks, trailing bytes and noncanonical headers.
    $ascii = [Text.Encoding]::ASCII
    if ($bytes.Length -lt 44 -or
        $ascii.GetString($bytes, 0, 4) -cne 'RIFF' -or
        [BitConverter]::ToUInt32($bytes, 4) -ne ($bytes.Length - 8) -or
        $ascii.GetString($bytes, 8, 8) -cne 'WAVEfmt ' -or
        [BitConverter]::ToUInt32($bytes, 16) -ne 16 -or
        [BitConverter]::ToUInt16($bytes, 20) -ne 1 -or
        $ascii.GetString($bytes, 36, 4) -cne 'data' -or
        [BitConverter]::ToUInt32($bytes, 40) -ne ($bytes.Length - 44)) { Reject 'wave-metadata' }
}

function Test-Png([byte[]]$bytes) {
    # The two checked-in icons have no text, EXIF or arbitrary profile chunks.
    if ([Convert]::ToHexString($bytes, 0, 8) -cne '89504E470D0A1A0A') { Reject 'png-signature' }
    $sizes = @{ IHDR = 13; sRGB = 1; gAMA = 4; pHYs = 9; IEND = 0 }
    for ($offset = 8; $offset -le $bytes.Length - 12; $offset += 12 + $length) {
        $length = [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($bytes, $offset))
        $type = [Text.Encoding]::ASCII.GetString($bytes, $offset + 4, 4)
        if ($length -lt 0 -or $length -gt $bytes.Length - $offset - 12 -or
            ($type -cne 'IDAT' -and ($type -cnotin $sizes.Keys -or $length -ne $sizes[$type]))) {
            Reject 'png-metadata'
        }
        if ($type -ceq 'IEND') {
            if ($offset + 12 -ne $bytes.Length) { Reject 'png-trailing-data' }
            return
        }
    }
    Reject 'png-structure'
}

function Test-DeflatedData([byte[]]$bytes, [int]$offset, [int]$size, [int]$expected) {
    $inputStream = [IO.MemoryStream]::new($bytes, $offset, $size, $false)
    $deflate = [IO.Compression.DeflateStream]::new($inputStream, [IO.Compression.CompressionMode]::Decompress)
    try {
        $outputBytes = [byte[]]::new($expected)
        $deflate.ReadExactly($outputBytes, 0, $expected)
        if ($deflate.ReadByte() -ne -1) { Reject 'compressed-debug-data' }
        Test-Bytes $outputBytes
    } finally {
        $deflate.Dispose()
        $inputStream.Dispose()
    }
}

function Test-SourceLink([byte[]]$bytes) {
    $link = Read-Json $bytes
    $mappings = $link.GetProperty('documents')
    # A single root wildcard covers every /_/ document, including generated files.
    if (@($link.EnumerateObject()).Count -ne 1 -or @($mappings.EnumerateObject()).Count -ne 1 -or
        $mappings.GetProperty('/_/*').GetString() -cnotmatch '\Ahttps://raw\.githubusercontent\.com/miqote69/CrescentAtlas/[0-9a-fA-F]{40}/\*\z') {
        Reject 'source-link'
    }
}

function Test-Assembly([byte[]]$bytes) {
    $stream = [IO.MemoryStream]::new($bytes, $false)
    $pe = [Reflection.PortableExecutable.PEReader]::new($stream)
    try {
        $metadata = [Reflection.Metadata.PEReaderExtensions]::GetMetadataReader($pe)
        $assembly = $metadata.GetAssemblyDefinition()
        if ($metadata.GetString($assembly.Name) -cne 'CrescentAtlas' -or
            $assembly.Version.ToString() -cne "$Version.0") { Reject 'assembly-identity' }

        $debug = $pe.ReadDebugDirectory()
        $codeViews = @($debug | Where-Object Type -eq 'CodeView')
        $embedded = @($debug | Where-Object Type -eq 'EmbeddedPortablePdb')
        if ($codeViews.Count -ne 1 -or $embedded.Count -ne 1) { Reject 'debug-directory' }
        $path = $pe.ReadCodeViewDebugDirectoryData($codeViews[0]).Path
        if ($path -cnotmatch '\A(?:/_/(?:[\w.-]+/)*)?CrescentAtlas\.pdb\z' -or
            $path -match '/\.{1,2}/') { Reject 'codeview' }

        $entry = $embedded[0]
        $provider = $pe.ReadEmbeddedPortablePdbDebugDirectoryData($entry)
        try {
            $pdb = $provider.GetMetadataReader()
            if (!$pdb.Documents.Count) { Reject 'missing-documents' }
            foreach ($handle in $pdb.Documents) {
                $name = $pdb.GetString($pdb.GetDocument($handle).Name)
                if ($name -cnotmatch '\A/_/(?:[^/\\:\x00-\x1f]+/)*[^/\\:\x00-\x1f]+\z' -or
                    $name -match '/\.{1,2}(?:/|$)') { Reject 'document-path' }
                Test-Text $name
            }
            # Document names use a segmented encoding. Scan decoded names above and
            # the whole uncompressed MPDB below, including heaps and custom records.
            Test-DeflatedData $bytes ($entry.DataPointer + 8) ($entry.DataSize - 8) $pdb.MetadataLength
            $links = $sources = 0
            foreach ($handle in $pdb.CustomDebugInformation) {
                $record = $pdb.GetCustomDebugInformation($handle)
                switch ($pdb.GetGuid($record.Kind).ToString()) {
                    'cc110556-a091-4d38-9fec-25ab9a351a6a' {
                        Test-SourceLink $pdb.GetBlobBytes($record.Value)
                        $links++
                    }
                    '0e8a571b-6926-466e-b4ad-8ab04611f5fe' {
                        $blob = $pdb.GetBlobBytes($record.Value)
                        $length = [BitConverter]::ToInt32($blob, 0)
                        if ($length -gt 0) { Test-DeflatedData $blob 4 ($blob.Length - 4) $length }
                        elseif ($length -ne 0) { Reject 'embedded-source' }
                        $sources++
                    }
                }
            }
            return [pscustomobject]@{ Documents = $pdb.Documents.Count; SourceLinks = $links; EmbeddedSources = $sources }
        } finally { $provider.Dispose() }
    } finally {
        $pe.Dispose()
        $stream.Dispose()
    }
}

try {
    if ($Version -cnotmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z') { Reject 'version' }
    $identifiers = @([Environment]::UserName, [Environment]::MachineName) + $PrivateIdentifiers +
        @($env:CRESCENTATLAS_PRIVATE_IDENTIFIERS -split '\r?\n')
    $identifiers = @($identifiers | Where-Object { ![string]::IsNullOrWhiteSpace($_) })
    # Signatures for probable leaks, not proof of the absence of every possible secret.
    $patterns = @{
        'local-path' = '[a-z]:[\\/][\w.-]{2,}|\\\\[\w.-]+\\[\w.-]{3,}|file:[\\/]|/(?:Users|home|var|mnt|Volumes|tmp|opt|root|private|builds|workspace)/'
        'email' = '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'
        'credential' = '(?:gh[pousr]_|github_pat_|sk-|xox[baprs]-)[a-z0-9_-]{12,}|(?:AKIA|ASIA)[A-Z0-9]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|(?:api[_-]?key|\btoken|[_-]token|accessToken|password|passwd|secret|authorization)["''\s]*[:=]["''\s]*\S+|Bearer\s+[a-z0-9._~+/-]{8,}|https?://[^/\s]+:[^/\s]+@'
    }
    foreach ($key in @($patterns.Keys)) {
        $patterns[$key] = [regex]::new($patterns[$key], 'IgnoreCase,CultureInvariant,NonBacktracking')
    }

    $names = @('CrescentAtlas.dll', 'CrescentAtlas.json', 'CrescentAtlas.deps.json', 'CrescentAtlas.FateSpawn.wav')
    foreach ($sound in 'PotAlert', 'PotAppeared', 'PotOneMinute', 'AfkFiveMinute', 'AfkSevenMinute', 'AfkNineMinute') {
        foreach ($language in 'ja', 'en') { $names += "CrescentAtlas.$sound.$language.wav" }
    }

    # Bind the hash, archive metadata and extraction to the same file snapshot.
    $zipBytes = [IO.File]::ReadAllBytes([IO.Path]::GetFullPath($ZipPath, $PWD.ProviderPath))
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($zipBytes))
    if ($PSBoundParameters.ContainsKey('ExpectedSha256') -and
        ![StringComparer]::OrdinalIgnoreCase.Equals($ExpectedSha256, $sha)) { Reject 'sha256' }
    $failure = 'archive'
    $zipStream = [IO.MemoryStream]::new($zipBytes, $false)
    $archive = [IO.Compression.ZipArchive]::new($zipStream, [IO.Compression.ZipArchiveMode]::Read)
    try {
        $actual = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($entry in $archive.Entries) { $null = $actual.Add($entry.FullName) }
        if ($archive.Entries.Count -ne $names.Count -or !$actual.SetEquals([string[]]$names)) {
            Reject 'unexpected-entries'
        }
        Test-Text $archive.Comment
        foreach ($entry in $archive.Entries) { Test-Text $entry.Comment }
        Test-Bytes $zipBytes
        $temp = [IO.Directory]::CreateTempSubdirectory('CrescentAtlas-')
        try {
            foreach ($entry in $archive.Entries) {
                $file = [IO.Path]::Combine($temp.FullName, $entry.FullName)
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $file)
                $bytes = [IO.File]::ReadAllBytes($file)
                Test-Bytes $bytes
                switch ($entry.FullName) {
                    'CrescentAtlas.dll' {
                        $failure = 'assembly-debug-data'
                        $report = Test-Assembly $bytes
                    }
                    'CrescentAtlas.json' {
                        $failure = 'manifest'
                        $manifest = Read-Json $bytes
                        if ($manifest.GetProperty('InternalName').GetString() -cne 'CrescentAtlas' -or
                            $manifest.GetProperty('DalamudApiLevel').GetInt32() -ne 15 -or
                            $manifest.GetProperty('AssemblyVersion').GetString() -cne "$Version.0" -or
                            $manifest.GetProperty('IconUrl').GetString() -cne 'https://raw.githubusercontent.com/miqote69/CrescentAtlas/main/images/icon-v44.png') {
                            Reject 'manifest'
                        }
                    }
                    'CrescentAtlas.deps.json' {
                        $failure = 'dependencies'
                        $deps = Read-Json $bytes
                        $null = $deps.GetProperty('libraries').GetProperty("CrescentAtlas/$Version")
                    }
                    default { Test-Wave $bytes }
                }
                $failure = 'archive'
            }
        } finally { $temp.Delete($true) }
    } finally {
        $archive.Dispose()
        $zipStream.Dispose()
    }
    $failure = 'public-metadata'
    foreach ($item in $PublicMetadataPath) {
        $bytes = [IO.File]::ReadAllBytes([IO.Path]::GetFullPath($item, $PWD.ProviderPath))
        Test-Bytes $bytes
        switch ([IO.Path]::GetExtension($item)) {
            '.png' { Test-Png $bytes }
            '.json' { $null = Read-Json $bytes }
            '.md' { Test-Text ([Text.UTF8Encoding]::new($false, $true).GetString($bytes)) }
            '.txt' { Test-Text ([Text.UTF8Encoding]::new($false, $true).GetString($bytes)) }
            default { Reject 'metadata-type' }
        }
    }
    Write-Output "Release privacy PASS SHA256=$sha Entries=$($actual.Count) CodeView=1 EmbeddedPDB=1 Documents=$($report.Documents) SourceLinks=$($report.SourceLinks) EmbeddedSources=$($report.EmbeddedSources) ExternalPDB=0 WAV=13 PublicMetadata=$($PublicMetadataPath.Count)"
} catch {
    [Console]::Error.WriteLine("Release privacy FAIL category=$failure")
    exit 1
}
exit 0
