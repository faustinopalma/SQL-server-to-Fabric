[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [string]$ItemName = 'FciPublisher',
    [string]$PublisherUrl = 'https://github.com/faustinopalma/SQL-server-to-Fabric/releases/download/publisher-latest/cdc-publisher.exe',
    # Re-download the binary and rewrite the configuration only.
    [switch]$UpdateOnly
)

# Deploys the Rust CDC publisher (labs/fci/publisher-rs) on the domain controller: an Open Mirroring item,
# the DC managed identity as workspace Contributor, a least-privilege SQL login and the SYSTEM scheduled task.
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$private = Join-Path $root "private\fci-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$workspace = Get-Content -Raw (Join-Path $private 'workspace.json') | ConvertFrom-Json
$base = 'https://api.fabric.microsoft.com/v1'

if (!$UpdateOnly) {
    $token = az account get-access-token --subscription $config.subscription `
        --resource https://api.fabric.microsoft.com --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain an access token for the Fabric API.' }
    $headers = @{ Authorization = "Bearer $token" }

    $mirrorFile = Join-Path $private 'publisher-mirror.json'
    if (Test-Path $mirrorFile) {
        $mirror = Get-Content -Raw $mirrorFile | ConvertFrom-Json
    } else {
        $definition = @{ properties = @{
            source = @{ type = 'GenericMirror'; typeProperties = @{} }
            target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
        } } | ConvertTo-Json -Depth 8 -Compress
        $body = @{
            displayName = $ItemName
            definition = @{ parts = @(@{
                path = 'mirroring.json'; payloadType = 'InlineBase64'
                payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($definition))
            }) }
        } | ConvertTo-Json -Depth 10
        $r = Invoke-WebRequest "$base/workspaces/$($workspace.id)/mirroredDatabases" -Method Post -Headers $headers `
            -ContentType 'application/json' -Body $body
        if ($r.StatusCode -eq 202) {
            $operation = @($r.Headers['x-ms-operation-id'])[0]
            $deadline = [DateTime]::UtcNow.AddMinutes(5)
            do {
                Start-Sleep -Seconds 5
                $status = Invoke-RestMethod "$base/operations/$operation" -Headers $headers
            } while ($status.status -notin 'Succeeded','Failed','Canceled' -and [DateTime]::UtcNow -lt $deadline)
            if ($status.status -ne 'Succeeded') { throw "Fabric create operation ended as $($status.status)." }
            $mirror = Invoke-RestMethod "$base/operations/$operation/result" -Headers $headers
        } else {
            $mirror = $r.Content | ConvertFrom-Json
        }
        if (!$mirror.id) { throw 'Fabric did not return a mirror ID.' }
        $mirror | ConvertTo-Json -Depth 8 | Set-Content $mirrorFile
    }
    $mirrorUri = "$base/workspaces/$($workspace.id)/mirroredDatabases/$($mirror.id)"
    $deadline = [DateTime]::UtcNow.AddMinutes(5)
    while (($state = (Invoke-RestMethod "$mirrorUri/getMirroringStatus" -Method Post -Headers $headers).status) -eq 'Initializing' -and
           [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Seconds 10 }
    if ($state -notin 'Running','Starting') {
        $null = Invoke-RestMethod "$mirrorUri/startMirroring" -Method Post -Headers $headers
    }
    "Open Mirroring item $($mirror.displayName): mirroring $((Invoke-RestMethod "$mirrorUri/getMirroringStatus" -Method Post -Headers $headers).status)"

    $principalId = az vm identity assign -g $config.resourceGroup -n $config.dc --subscription $config.subscription `
        --query systemAssignedIdentity -o tsv
    if ($LASTEXITCODE -ne 0 -or !$principalId) { throw 'Could not enable the DC system-assigned managed identity.' }
    $assignments = (Invoke-RestMethod "$base/workspaces/$($workspace.id)/roleAssignments" -Headers $headers).value
    if (!($assignments | Where-Object { $_.principal.id -eq $principalId })) {
        $null = Invoke-RestMethod "$base/workspaces/$($workspace.id)/roleAssignments" -Method Post -Headers $headers `
            -ContentType 'application/json' -Body (@{ principal = @{ id = $principalId; type = 'ServicePrincipal' }; role = 'Contributor' } | ConvertTo-Json)
    }
    "DC managed identity is workspace Contributor."
    & (Join-Path $PSScriptRoot 'Invoke-FciGuest.ps1') -Prefix $Prefix -Phase PublisherGrant -HostRole DC -DomainUser
}
& (Join-Path $PSScriptRoot 'Invoke-FciGuest.ps1') -Prefix $Prefix -Phase PublisherInstall -HostRole DC -PublisherUrl $PublisherUrl
