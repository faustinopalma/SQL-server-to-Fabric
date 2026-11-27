-- Run in master through the virtual SQL Server name after the two-node FCI is online.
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
IF (SELECT is_cdc_enabled FROM sys.databases WHERE database_id = DB_ID()) = 0
    EXEC sys.sp_cdc_enable_db;
IF NOT EXISTS (SELECT 1 FROM cdc.change_tables WHERE capture_instance = N'dbo_Orders')
    EXEC sys.sp_cdc_enable_table @source_schema=N'dbo', @source_name=N'Orders',
        @role_name=N'OrdersCdcReaders', @supports_net_changes=1, @allow_partition_switch=0;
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
    END;
    COMMIT TRANSACTION;
    SELECT CONVERT(sysname, SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS PhysicalNode;
END;
