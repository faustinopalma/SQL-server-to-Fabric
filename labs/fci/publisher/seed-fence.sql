SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @fence varchar(8000) = '$(Fence)';
IF DATALENGTH(@fence) <> 20 OR @fence COLLATE Latin1_General_100_BIN2 LIKE '%[^a-fA-F0-9]%'
    THROW 50001, 'Fence must be 20 hexadecimal digits.', 1;

BEGIN TRANSACTION;
INSERT dbo.Orders (OrderId, Status, Amount) VALUES (-2147483648, @fence, 0.00);
DELETE dbo.Orders WHERE OrderId = -2147483648;
COMMIT TRANSACTION;
