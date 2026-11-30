-- Removes CDC change rows older than @KeepMinutes from every capture instance of the current database.
-- Run it only after Fabric has applied every earlier change (exact parity): rows below the new low-water
-- mark are no longer available to the mirror. The cleanup job's own retention is left unchanged.
SET NOCOUNT ON;
DECLARE @changeRows TABLE (Moment varchar(6), ChangeRows bigint, ChangeMb bigint);
INSERT @changeRows
SELECT 'before', SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END), SUM(ps.reserved_page_count) / 128
FROM sys.dm_db_partition_stats AS ps JOIN sys.tables AS t ON t.object_id = ps.object_id
WHERE t.schema_id = SCHEMA_ID(N'cdc') AND t.name LIKE N'%[_]CT';

DECLARE @lsn binary(10) = sys.fn_cdc_map_time_to_lsn(N'largest less than or equal', DATEADD(minute, -@KeepMinutes, GETDATE()));
DECLARE @instance sysname;
DECLARE instances CURSOR LOCAL FAST_FORWARD FOR SELECT capture_instance FROM cdc.change_tables;
OPEN instances;
FETCH NEXT FROM instances INTO @instance;
WHILE @@FETCH_STATUS = 0
BEGIN
    -- Equal LSNs still run: an interrupted earlier pass has already moved the low-water mark but left rows to delete.
    IF @lsn >= sys.fn_cdc_get_min_lsn(@instance)
        EXEC sys.sp_cdc_cleanup_change_table @capture_instance = @instance, @low_water_mark = @lsn, @threshold = 20000;
    FETCH NEXT FROM instances INTO @instance;
END
CLOSE instances;
DEALLOCATE instances;

INSERT @changeRows
SELECT 'after', SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END), SUM(ps.reserved_page_count) / 128
FROM sys.dm_db_partition_stats AS ps JOIN sys.tables AS t ON t.object_id = ps.object_id
WHERE t.schema_id = SCHEMA_ID(N'cdc') AND t.name LIKE N'%[_]CT';

SELECT c.Moment, c.ChangeRows, c.ChangeMb, m.tran_end_time AS LowWaterTime
FROM @changeRows AS c
LEFT JOIN cdc.lsn_time_mapping AS m ON m.start_lsn = @lsn;
