-- Run in the lab database through the listener or virtual name (the writable primary).
-- One call is one transaction: it inserts a block of @Rows orders, updates the previous block of the same
-- stream, deletes a quarter of the block before that, and logs one dbo.LoadEvents row with the commit node.
-- The operation GUID makes retries idempotent when a commit is acknowledged during a failover.
CREATE OR ALTER PROCEDURE dbo.ApplyOrderBatch
    @OperationId uniqueidentifier,
    @FirstOrderId int,
    @Rows int,
    @Amount decimal(12,2)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Node varchar(64) = CONVERT(varchar(64), SERVERPROPERTY('ComputerNamePhysicalNetBIOS'));
    BEGIN TRANSACTION;
    IF NOT EXISTS (SELECT 1 FROM dbo.AppliedOperations WITH (UPDLOCK, HOLDLOCK) WHERE OperationId = @OperationId)
    BEGIN
        INSERT dbo.Orders (OrderId, Status, Amount)
        SELECT @FirstOrderId + n, 'New', @Amount
        FROM (SELECT TOP (@Rows) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS n
              FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS numbers;
        UPDATE dbo.Orders SET Status = 'Paid', Amount = Amount + 1.25
        WHERE OrderId >= @FirstOrderId - @Rows AND OrderId < @FirstOrderId;
        DELETE dbo.Orders
        WHERE OrderId >= @FirstOrderId - 2 * @Rows AND OrderId < @FirstOrderId - @Rows AND OrderId % 4 = 0;
        INSERT dbo.AppliedOperations (OperationId) VALUES (@OperationId);
        INSERT dbo.LoadEvents (OperationId, OrderId, Operation, PhysicalNode, CommittedAtUtc)
        VALUES (@OperationId, @FirstOrderId, 'B', @Node, SYSUTCDATETIME());
    END;
    COMMIT TRANSACTION;
    SELECT @Node AS PhysicalNode;
END;
GO
-- One large transaction for the long-transaction test: updates every order in an ID range.
CREATE OR ALTER PROCEDURE dbo.ApplyLargeUpdate
    @OperationId uniqueidentifier,
    @FromOrderId int,
    @ToOrderId int
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Node varchar(64) = CONVERT(varchar(64), SERVERPROPERTY('ComputerNamePhysicalNetBIOS'));
    DECLARE @Changed int = 0;
    BEGIN TRANSACTION;
    IF NOT EXISTS (SELECT 1 FROM dbo.AppliedOperations WITH (UPDLOCK, HOLDLOCK) WHERE OperationId = @OperationId)
    BEGIN
        UPDATE dbo.Orders SET Amount = Amount + 0.01 WHERE OrderId >= @FromOrderId AND OrderId < @ToOrderId;
        SET @Changed = @@ROWCOUNT;
        INSERT dbo.AppliedOperations (OperationId) VALUES (@OperationId);
        INSERT dbo.LoadEvents (OperationId, OrderId, Operation, PhysicalNode, CommittedAtUtc)
        VALUES (@OperationId, @FromOrderId, 'L', @Node, SYSUTCDATETIME());
    END;
    COMMIT TRANSACTION;
    SELECT @Node AS PhysicalNode, @Changed AS ChangedRows;
END;
