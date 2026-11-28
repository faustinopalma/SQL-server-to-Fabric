-- Run in master through the virtual SQL Server name after the two-node FCI is online (SQL Server 2025).
IF DB_ID(N'FciMirrorLab') IS NULL CREATE DATABASE FciMirrorLab;
GO
USE FciMirrorLab;
GO
IF OBJECT_ID(N'dbo.Orders', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Orders
    (
        OrderId int NOT NULL CONSTRAINT PK_Orders PRIMARY KEY,
        Status varchar(20) NOT NULL,
        Amount decimal(12,2) NOT NULL
    );
    INSERT dbo.Orders (OrderId, Status, Amount) VALUES (1, 'Initial', 10.00);
END;
IF OBJECT_ID(N'dbo.AppliedOperations', N'U') IS NULL
    CREATE TABLE dbo.AppliedOperations
    (
        OperationId uniqueidentifier NOT NULL CONSTRAINT PK_AppliedOperations PRIMARY KEY
    );
-- Insert-only log written in the same transaction as each order change. Mirrored rows carry the
-- committing node and commit time, so Fabric-side polling can measure latency across failovers.
IF OBJECT_ID(N'dbo.LoadEvents', N'U') IS NULL
    CREATE TABLE dbo.LoadEvents
    (
        EventId bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_LoadEvents PRIMARY KEY,
        OperationId uniqueidentifier NOT NULL,
        OrderId int NOT NULL,
        Operation char(1) NOT NULL,
        PhysicalNode varchar(64) NOT NULL,
        CommittedAtUtc datetime2(3) NOT NULL
    );
-- SQL Server 2025 mirroring reads the change feed; CDC is not enabled.
-- Setup enabled mixed mode for the Fabric gateway login; sa is not used.
IF EXISTS (SELECT 1 FROM sys.server_principals WHERE sid = 0x01 AND is_disabled = 0)
BEGIN
    DECLARE @DisableSa nvarchar(300) = N'ALTER LOGIN ' + QUOTENAME(SUSER_SNAME(0x01)) + N' DISABLE';
    EXEC (@DisableSa);
END;
GO
CREATE OR ALTER PROCEDURE dbo.ApplyOrderChange
    @OperationId uniqueidentifier,
    @OrderId int,
    @Operation char(1),
    @Amount decimal(12,2)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRANSACTION;
    IF NOT EXISTS (SELECT 1 FROM dbo.AppliedOperations WITH (UPDLOCK, HOLDLOCK) WHERE OperationId=@OperationId)
    BEGIN
        DECLARE @Changed int;
        IF @Operation='I'
        BEGIN
            INSERT dbo.Orders (OrderId, Status, Amount) VALUES (@OrderId, 'New', @Amount);
            SET @Changed=@@ROWCOUNT;
        END
        ELSE IF @Operation='U'
        BEGIN
            UPDATE dbo.Orders SET Status='Paid', Amount=@Amount WHERE OrderId=@OrderId;
            SET @Changed=@@ROWCOUNT;
        END
        ELSE IF @Operation='D'
        BEGIN
            DELETE dbo.Orders WHERE OrderId=@OrderId;
            SET @Changed=@@ROWCOUNT;
        END
        ELSE THROW 51000, 'Unsupported synthetic order operation.', 1;
        IF @Changed <> 1 THROW 51001, 'Expected one source order change.', 1;
        INSERT dbo.AppliedOperations (OperationId) VALUES (@OperationId);
        INSERT dbo.LoadEvents (OperationId, OrderId, Operation, PhysicalNode, CommittedAtUtc)
        VALUES (@OperationId, @OrderId, @Operation,
                CONVERT(varchar(64), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')), SYSUTCDATETIME());
    END;
    COMMIT TRANSACTION;
    SELECT CONVERT(sysname, SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS PhysicalNode;
END;
