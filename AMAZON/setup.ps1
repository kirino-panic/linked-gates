param(
    [string] $ServerUrl,
    [string] $PrepareTo
)

$ErrorActionPreference = 'Stop'
$ampify = (Get-Command ampify -CommandType Application -ErrorAction Stop).Source

if ([string]::IsNullOrWhiteSpace($ServerUrl)) {
    $ServerUrl = Read-Host 'Enter your HTTPS scrobbling server URL'
}
$ServerUrl = $ServerUrl.Trim()
$uri = $null
if ($ServerUrl -notmatch '(?i)^https://[a-z0-9.-]+(?:/[^?#\s\\\x00-\x1f\x7f]*)?$' -or
    -not [Uri]::TryCreate($ServerUrl, [UriKind]::Absolute, [ref] $uri) -or
    @([UriHostNameType]::Dns, [UriHostNameType]::IPv4) -notcontains $uri.HostNameType) {
    throw 'Enter an HTTPS base URL or full submission URL, with no explicit port, query string, or fragment.'
}
$ServerUrl = $uri.AbsoluteUri.TrimEnd('/')
$serverHost = $uri.IdnHost.ToLowerInvariant()

$appId = 'linked-gate-amazon'
$source = Join-Path $PSScriptRoot $appId
$manifest = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $source 'manifest.json') | ConvertFrom-Json
$main = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $source 'main.js')
$marker = 'const DEFAULT_SERVER = "";'
if ($manifest.id -ne $appId -or -not $main.Contains($marker)) {
    throw 'The app template is missing its server setup marker.'
}
$main = $main.Replace($marker, 'const DEFAULT_SERVER = ' + (ConvertTo-Json -Compress -InputObject $ServerUrl) + ';')
$manifest.permissions = @($manifest.permissions + "network:$serverHost" | Select-Object -Unique)

$temporary = [string]::IsNullOrWhiteSpace($PrepareTo)
if ($temporary) {
    $parent = Join-Path ([IO.Path]::GetTempPath()) ('linked-gate-' + [guid]::NewGuid().ToString('N'))
    [void] [IO.Directory]::CreateDirectory($parent)
} else {
    $parent = (Resolve-Path -LiteralPath $PrepareTo).ProviderPath
}
$target = Join-Path $parent $appId
if (Test-Path -LiteralPath $target) { throw "The prepared app folder already exists at $target." }

try {
    [void] [IO.Directory]::CreateDirectory($target)
    $utf8 = [Text.UTF8Encoding]::new($false)
    [IO.File]::WriteAllText((Join-Path $target 'manifest.json'), ($manifest | ConvertTo-Json -Depth 10), $utf8)
    [IO.File]::WriteAllText((Join-Path $target 'main.js'), $main, $utf8)

    & $ampify validate $target
    if ($LASTEXITCODE -ne 0) { throw 'Ampify could not validate the prepared app.' }
    if (-not $temporary) {
        Write-Host "Prepared app: $target"
        return
    }

    & $ampify --max-cycles 1 dev $target
    if ($LASTEXITCODE -ne 0) { throw 'Ampify could not install the app.' }
    $installed = Join-Path (& $ampify path apps) $appId
    foreach ($file in 'manifest.json', 'main.js') {
        if ((Get-FileHash -LiteralPath (Join-Path $installed $file)).Hash -ne
            (Get-FileHash -LiteralPath (Join-Path $target $file)).Hash) {
            throw "Ampify did not install the prepared $file."
        }
    }
    Write-Host 'Open Linked Gate Settings in Apple Music to enter your token.'
} finally {
    if ($temporary) {
        foreach ($file in 'manifest.json', 'main.js') {
            [IO.File]::Delete((Join-Path $target $file))
        }
        if ([IO.Directory]::Exists($target)) { [IO.Directory]::Delete($target) }
        [IO.Directory]::Delete($parent)
    }
}
