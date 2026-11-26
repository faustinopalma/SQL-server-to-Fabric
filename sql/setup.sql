USE master;
IF DB_ID(N'FabricMirrorLab') IS NULL
    EXEC (N'CREATE DATABASE FabricMirrorLab');
GO
USE FabricMirrorLab;
IF OBJECT_ID(N'dbo.Orders', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Orders (
        OrderId bigint IDENTITY NOT NULL CONSTRAINT PK_Orders PRIMARY KEY,
        RunId char(36) NOT NULL,
        CustomerId int NOT NULL,
        Amount decimal(12,2) NOT NULL,
        Status varchar(12) NOT NULL,
        UpdatedUtc datetime2(3) NOT NULL
    );
    CREATE INDEX IX_Orders_RunId ON dbo.Orders (RunId, OrderId);
END;
IF (SELECT is_cdc_enabled FROM sys.databases WHERE database_id = DB_ID()) = 0
    EXEC sys.sp_cdc_enable_db;
IF NOT EXISTS (SELECT 1 FROM cdc.change_tables WHERE capture_instance = N'dbo_Orders')
    EXEC sys.sp_cdc_enable_table @source_schema = N'dbo', @source_name = N'Orders',
        @role_name = N'OrdersCdcReaders', @supports_net_changes = 1, @allow_partition_switch = 0;
GO
CREATE OR ALTER PROCEDURE dbo.WriteOrder
    @RunId char(36),
    @Operation varchar(6),
    @OrderId bigint = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @Operation IS NULL OR @Operation NOT IN ('INSERT', 'UPDATE', 'DELETE')
        THROW 51000, 'Unsupported order operation.', 1;
    DECLARE @UpdatedUtc datetime2(3) = SYSUTCDATETIME();
    BEGIN TRANSACTION;
    IF @Operation = 'INSERT'
    BEGIN
        INSERT dbo.Orders (RunId, CustomerId, Amount, Status, UpdatedUtc)
            VALUES (@RunId, 1 + ABS(CONVERT(bigint, CHECKSUM(NEWID()))) % 1000,
                    (100 + ABS(CONVERT(bigint, CHECKSUM(NEWID()))) % 9901) / 100.0,
                    'New', @UpdatedUtc);
        SET @OrderId = SCOPE_IDENTITY();
    END
    ELSE IF @Operation = 'UPDATE'
    BEGIN
        UPDATE dbo.Orders SET Status = 'Paid', UpdatedUtc = @UpdatedUtc
            WHERE OrderId = @OrderId AND RunId = @RunId AND Status = 'New';
        IF @@ROWCOUNT <> 1
            THROW 51001, 'The order was not found or was already paid.', 1;
    END
    ELSE
    BEGIN
        DELETE dbo.Orders WHERE OrderId = @OrderId AND RunId = @RunId;
        IF @@ROWCOUNT <> 1
            THROW 51002, 'The order was not found for deletion.', 1;
    END;
    COMMIT TRANSACTION;
    SELECT @OrderId AS OrderId, SYSUTCDATETIME() AS CommitObservedUtc;
END;
GO
