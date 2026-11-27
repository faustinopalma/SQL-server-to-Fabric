[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$FabricEndpoint,
    [Parameter(Mandatory)][string]$MirrorName,
    [Parameter(Mandatory)][securestring]$FabricToken,
    [Parameter(Mandatory)][ValidateRange(100, 2147483600)][int]$FirstOrderId,
    [ValidateRange(1,20)][int]$Cycles = 3,
    [ValidateRange(15,600)][int]$TimeoutSeconds = 180
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Data
function Invoke-OrderQuery($Connection, [string]$Sql, [hashtable]$Parameters = @{}) {
    $command = $Connection.CreateCommand()
    try {
        $command.CommandText = $Sql
        $command.CommandTimeout = 5
        foreach ($p in $Parameters.GetEnumerator()) { [void]$command.Parameters.AddWithValue("@$($p.Key)", $p.Value) }
        $reader = $command.ExecuteReader()
        try {
            while ($reader.Read()) {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) { $row[$reader.GetName($i)] = $reader.GetValue($i) }
                [pscustomobject]$row
            }
        } finally { $reader.Dispose() }
    } finally { $command.Dispose() }
}

$src = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
    'Initial Catalog=FciMirrorLab;Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=4;Pooling=False')
$src['Data Source'] = "tcp:${Source},1433"
$dst = [System.Data.SqlClient.SqlConnectionStringBuilder]::new('Encrypt=True;Connect Timeout=5')
$dst['Data Source'] = "tcp:${FabricEndpoint},1433"
$dst['Initial Catalog'] = $MirrorName
$target = [System.Data.SqlClient.SqlConnection]::new($dst.ConnectionString)
$target.AccessToken = [pscredential]::new('token', $FabricToken).GetNetworkCredential().Password
try {
    $target.Open()
    $events = for ($cycle = 0; $cycle -lt $Cycles; $cycle++) {
        $id = $FirstOrderId + 2 * $cycle
        foreach ($operation in 'I','U','D','I') {
            $amount = [decimal](12 + $cycle)
            if ($operation -eq 'U') { $amount += [decimal]0.25 }
            $eventId = [guid]::NewGuid()
            $started = [DateTime]::UtcNow
            $retry = [Diagnostics.Stopwatch]::StartNew()
            $attempts = 0
            while ($true) {
                $origin = [System.Data.SqlClient.SqlConnection]::new($src.ConnectionString)
                $attempts++
                try {
                    $origin.Open()
                    $commit = Invoke-OrderQuery $origin 'EXEC dbo.ApplyOrderChange @OperationId,@OrderId,@Operation,@Amount' `
                        @{ OperationId = $eventId; OrderId = $id; Operation = $operation; Amount = $amount }
                    break
                } catch {
                    $cause = $_.Exception.GetBaseException()
                    if ($cause -isnot [System.Data.SqlClient.SqlException] -or
                        $cause.Number -notin -2,20,53,64,121,233,258,4060,10053,10054,10060,11001 -or
                        $retry.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw }
                    Start-Sleep -Seconds 1
                } finally { $origin.Dispose() }
            }
            if (!$commit.PhysicalNode) { throw 'Source did not report the physical SQL node.' }
            $committed = [DateTime]::UtcNow
            $wait = [Diagnostics.Stopwatch]::StartNew()
            do {
                $row = Invoke-OrderQuery $target 'SELECT Status, Amount FROM dbo.Orders WHERE OrderId=@OrderId' @{ OrderId=$id }
                $seen = switch ($operation) {
                    I { $row.Status -eq 'New' -and $row.Amount -eq $amount }
                    U { $row.Status -eq 'Paid' -and $row.Amount -eq $amount }
                    D { $null -eq $row }
                }
                if (!$seen) { Start-Sleep -Seconds 1 }
            } until ($seen -or $wait.Elapsed.TotalSeconds -ge $TimeoutSeconds)
            if (!$seen) { throw "Fabric did not reflect operation $operation on order $id." }
            [pscustomobject]@{
                orderId = $id; operationId = $eventId; operation = $operation
                owner = $commit.PhysicalNode; sqlAttempts = $attempts
                firstAttemptUtc = $started; acknowledgedUtc = $committed
                visibleUtc = [DateTime]::UtcNow; visibilityMs = $wait.ElapsedMilliseconds
            }
            if ($operation -eq 'D') { $id++ }
        }
    }
    $origin = [System.Data.SqlClient.SqlConnection]::new($src.ConnectionString)
    try {
        $origin.Open()
        $sql = 'SELECT OrderId, Status, Amount FROM dbo.Orders WHERE OrderId BETWEEN @First AND @Last ORDER BY OrderId'
        $params = @{ First = $FirstOrderId; Last = $FirstOrderId + 2 * $Cycles - 1 }
        $sourceRows = @(Invoke-OrderQuery $origin $sql $params)
        $targetRows = @(Invoke-OrderQuery $target $sql $params)
        if ($sourceRows.Count -ne $Cycles -or
            (ConvertTo-Json -InputObject $sourceRows -Compress) -ne (ConvertTo-Json -InputObject $targetRows -Compress)) {
            throw 'Final source and Fabric order states differ.'
        }
    } finally { $origin.Dispose() }
    $events | ConvertTo-Json -Depth 4 -Compress
} finally { $target.Dispose() }
