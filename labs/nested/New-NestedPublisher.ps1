[CmdletBinding()]
param(
    [string]$Prefix = 'fmnst',
    [string]$ItemName = 'AgFciPublisher',
    # Guest that runs the publisher; it must be Arc-connected (Arc phase with only=<vm>).
    [string]$Vm = 'GW02',
    [string]$Server = 'AGL22.onprem.test,14334',
    [string]$Database = 'AgFciLab',
    [ValidateSet('ReadWrite', 'ReadOnly')][string]$ApplicationIntent = 'ReadOnly',
    [string]$PublisherUrl = 'https://github.com/faustinopalma/SQL-server-to-Fabric/releases/download/publisher-latest/cdc-publisher.exe'
)

# Deploys the Rust CDC publisher (labs/fci/publisher-rs) on a nested-lab guest: an Open Mirroring item, the guest's
# Arc system-assigned identity as workspace Contributor, and the SYSTEM scheduled task (NestedHost.ps1, Publisher phase).
# With ApplicationIntent=ReadOnly the AG listener routes the session to the readable secondary.
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$private = Join-Path $root "private\nested-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$workspace = Get-Content -Raw (Join-Path $root 'private\fci-fmfci\workspace.json') | ConvertFrom-Json
$base = 'https://api.fabric.microsoft.com/v1'
$token = az account get-access-token --resource https://api.fabric.microsoft.com --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not get a Fabric token.' }
$headers = @{ Authorization = "Bearer $token" }

$mirrorFile = Join-Path $private "publisher-$ItemName.json"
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
    $r = Invoke-WebRequest "$base/workspaces/$($workspace.id)/mirroredDatabases" -Method Post -Headers $headers -ContentType 'application/json' -Body $body
    if ($r.StatusCode -eq 202) {
        $operation = @($r.Headers['x-ms-operation-id'])[0]
        $deadline = [DateTime]::UtcNow.AddMinutes(5)
        do {
            Start-Sleep -Seconds 5
            $status = Invoke-RestMethod "$base/operations/$operation" -Headers $headers
        } while ($status.status -notin 'Succeeded', 'Failed', 'Canceled' -and [DateTime]::UtcNow -lt $deadline)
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
if ($state -notin 'Running', 'Starting') { $null = Invoke-RestMethod "$mirrorUri/startMirroring" -Method Post -Headers $headers }
"Open Mirroring item ${ItemName}: $((Invoke-RestMethod "$mirrorUri/getMirroringStatus" -Method Post -Headers $headers).status)"

$machine = az rest --method get --url "https://management.azure.com/subscriptions/$($config.subscription)/resourceGroups/$($config.resourceGroup)/providers/Microsoft.HybridCompute/machines/$Vm`?api-version=2024-07-10" | ConvertFrom-Json
$principalId = $machine.identity.principalId
if (!$principalId) { throw "$Vm has no Arc system-assigned identity; run the Arc phase with only=$Vm." }
$assignments = (Invoke-RestMethod "$base/workspaces/$($workspace.id)/roleAssignments" -Headers $headers).value
if (!($assignments | Where-Object { $_.principal.id -eq $principalId })) {
    $null = Invoke-RestMethod "$base/workspaces/$($workspace.id)/roleAssignments" -Method Post -Headers $headers `
        -ContentType 'application/json' -Body (@{ principal = @{ id = $principalId; type = 'ServicePrincipal' }; role = 'Contributor' } | ConvertTo-Json)
}
"$Vm Arc identity $principalId is workspace Contributor."

$landing = "https://onelake.dfs.fabric.microsoft.com/$($workspace.id)/$($mirror.id)/Files/LandingZone"
# The listener and replica certificates are issued by the domain CA, which the gateway members trust.
$toml = (Get-Content -Raw (Join-Path $root 'labs\fci\publisher-rs\publisher.toml.example')) `
    -replace '(?m)^server = .*$', "server = `"$Server`"" `
    -replace '(?m)^database = .*$', "database = `"$Database`"" `
    -replace '(?m)^trust_server_certificate = \S+', 'trust_server_certificate = false' `
    -replace '(?m)^multi_subnet_failover = \S+', 'multi_subnet_failover = false' `
    -replace '(?m)^application_intent = "\w+"', "application_intent = `"$ApplicationIntent`"" `
    -replace '(?m)^landing_zone = .*$', "landing_zone = `"$landing`"" `
    -replace '(?m)^auth = "msi"', 'auth = "arc"'
& (Join-Path $PSScriptRoot 'Invoke-NestedHost.ps1') -Prefix $Prefix -Phase Publisher -Data @{ vm = $Vm; publisherToml = $toml; publisherUrl = $PublisherUrl } -TimeoutMinutes 30
