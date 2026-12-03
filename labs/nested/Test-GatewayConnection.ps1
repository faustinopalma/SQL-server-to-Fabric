[CmdletBinding()]
param(
    # Cases to run, from the catalog below.
    [Parameter(Mandatory)][string[]]$Case,
    # Server-side state during the run (for example baseline, selfsigned, winonly), recorded with each result.
    [string]$State = 'baseline',
    [string]$Prefix = 'fmnst'
)

# Creates a Fabric connection to SQL22\INST22 through the on-premises data gateway cluster with the connection
# test enabled, as the portal does when a mirrored database is created, records the outcome and deletes the connection.
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$private = Join-Path $root "private\nested-$Prefix"
. (Join-Path $PSScriptRoot 'GatewayCredential.ps1')
$gateway = Get-Content -Raw (Join-Path $private 'gateway.json') | ConvertFrom-Json
$mirror = Import-Clixml (Join-Path $private 'mirror-login.clixml')
$win = Import-Clixml (Join-Path $private 'win-login.clixml')
$logins = @{
    mirror = @{ user = $mirror.UserName; password = $mirror.GetNetworkCredential().Password; type = 'Basic' }
    wrong  = @{ user = $mirror.UserName; password = 'Wrong-' + [guid]::NewGuid().ToString('N'); type = 'Basic' }
    nouser = @{ user = 'fabric_nouser'; password = $mirror.GetNetworkCredential().Password; type = 'Basic' }
    win    = @{ user = "ONPREM\$($win.UserName)"; password = $win.GetNetworkCredential().Password; type = 'Windows' }
}
$cases = @{
    fqdn          = @{ server = 'SQL22.onprem.test,14331'; login = 'mirror'; encryption = 'Encrypted' }
    fqdnplain     = @{ server = 'SQL22.onprem.test,14331'; login = 'mirror'; encryption = 'NotEncrypted' }
    named         = @{ server = 'SQL22.onprem.test\INST22'; login = 'mirror'; encryption = 'Encrypted' }
    node1         = @{ server = 'SQLN1.onprem.test,14331'; login = 'mirror'; encryption = 'Encrypted' }
    node2         = @{ server = 'SQLN2.onprem.test,14331'; login = 'mirror'; encryption = 'Encrypted' }
    nodenamed     = @{ server = 'SQLN1.onprem.test\INST22'; login = 'mirror'; encryption = 'Encrypted' }
    ip            = @{ server = '192.168.50.41,14331'; login = 'mirror'; encryption = 'Encrypted' }
    ipplain       = @{ server = '192.168.50.41,14331'; login = 'mirror'; encryption = 'NotEncrypted' }
    unresolved    = @{ server = 'SQL22.contoso.test,14331'; login = 'mirror'; encryption = 'Encrypted' }
    defaultport   = @{ server = 'SQL22.onprem.test'; login = 'mirror'; encryption = 'Encrypted' }
    wrongpassword = @{ server = 'SQL22.onprem.test,14331'; login = 'wrong'; encryption = 'Encrypted' }
    nodbuser      = @{ server = 'SQL22.onprem.test,14331'; login = 'nouser'; encryption = 'Encrypted' }
    wrongdb       = @{ server = 'SQL22.onprem.test,14331'; login = 'mirror'; encryption = 'Encrypted'; database = 'FciMirrorLabX' }
    windows       = @{ server = 'SQL22.onprem.test,14331'; login = 'win'; encryption = 'Encrypted' }
    windowsplain  = @{ server = 'SQL22.onprem.test,14331'; login = 'win'; encryption = 'NotEncrypted' }
}

$token = az account get-access-token --resource https://api.fabric.microsoft.com --query accessToken -o tsv
if ($LASTEXITCODE -ne 0) { throw 'Could not get a Fabric token.' }
$headers = @{ Authorization = "Bearer $token" }
$base = 'https://api.fabric.microsoft.com/v1'
$members = (Invoke-RestMethod "$base/gateways/$($gateway.gatewayClusterId)/members" -Headers $headers).value
$out = Join-Path $private 'connection-tests'
[void](New-Item -ItemType Directory -Force $out)

foreach ($name in $Case) {
    $c = $cases[$name]
    if (!$c) { throw "Unknown case $name." }
    $l = $logins[$c.login]
    $database = if ($c.database) { $c.database } else { 'FciMirrorLab' }
    $request = @{
        connectivityType = 'OnPremisesGateway'
        gatewayId = $gateway.gatewayClusterId
        displayName = "$Prefix conntest $State $name $([guid]::NewGuid().ToString('N').Substring(0, 6))"
        privacyLevel = 'Organizational'
        connectionDetails = @{
            type = 'SQL'
            creationMethod = 'SQL'
            parameters = @(
                @{ dataType = 'Text'; name = 'server'; value = $c.server }
                @{ dataType = 'Text'; name = 'database'; value = $database }
            )
        }
        credentialDetails = @{
            connectionEncryption = $c.encryption
            skipTestConnection = $false
            singleSignOnType = 'None'
            credentials = New-GatewayCredentials $members $l.user $l.password $l.type
        }
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $result = [ordered]@{
        utc = [DateTime]::UtcNow.ToString('s'); state = $State; case = $name; server = $c.server; database = $database
        auth = $l.type; login = $l.user; encryption = $c.encryption
    }
    try {
        $connection = Invoke-RestMethod "$base/connections" -Method Post -Headers $headers -ContentType 'application/json' `
            -Body ($request | ConvertTo-Json -Depth 10)
        $result.outcome = 'created'
        $null = Invoke-RestMethod "$base/connections/$($connection.id)" -Method Delete -Headers $headers
    } catch {
        $result.outcome = 'failed'
        $result.http = [int]$_.Exception.Response.StatusCode
        $body = $_.ErrorDetails.Message
        try {
            $e = $body | ConvertFrom-Json
            $result.errorCode = $e.errorCode
            $result.message = $e.message
            $result.details = @($e.moreDetails | ForEach-Object { "$($_.errorCode): $($_.message)" }) -join ' || '
        } catch { $result.message = $body }
    }
    $result.seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1)
    [pscustomobject]$result | ConvertTo-Json -Compress | Add-Content (Join-Path $out 'results.jsonl')
    [pscustomobject]$result
}
