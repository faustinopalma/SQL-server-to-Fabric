-- Run in master on every instance that can host the lab database; @Db is the database name.
-- Production databases run in FULL recovery with frequent log backups. The lab writes them to NUL:
-- the log chain and truncation behave as in production without storing backup files.
DECLARE @IsSecondary bit = CASE WHEN EXISTS (SELECT 1 FROM sys.dm_hadr_database_replica_states
    WHERE database_id = DB_ID(@Db) AND is_local = 1 AND is_primary_replica = 0) THEN 1 ELSE 0 END;
DECLARE @Sql nvarchar(max);
IF DB_ID(@Db) IS NOT NULL AND @IsSecondary = 0
BEGIN
    IF (SELECT recovery_model_desc FROM sys.databases WHERE name = @Db) = N'SIMPLE'
    BEGIN
        SET @Sql = N'ALTER DATABASE ' + QUOTENAME(@Db) + N' SET RECOVERY FULL';
        EXEC (@Sql);
    END;
    -- A NULL last_log_backup_lsn means no base backup yet: the log still truncates as in SIMPLE recovery.
    IF (SELECT last_log_backup_lsn FROM sys.database_recovery_status WHERE database_id = DB_ID(@Db)) IS NULL
    BEGIN
        SET @Sql = N'BACKUP DATABASE ' + QUOTENAME(@Db) + N' TO DISK = N''NUL''';
        EXEC (@Sql);
    END;
END;
DECLARE @Job sysname = N'StressLab log backup';
DECLARE @Command nvarchar(max) = REPLACE(N'IF DB_ID(N''__DB__'') IS NOT NULL
AND NOT EXISTS (SELECT 1 FROM sys.dm_hadr_database_replica_states
                WHERE database_id = DB_ID(N''__DB__'') AND is_local = 1 AND is_primary_replica = 0)
AND (SELECT recovery_model_desc FROM sys.databases WHERE name = N''__DB__'') = N''FULL''
AND (SELECT last_log_backup_lsn FROM sys.database_recovery_status WHERE database_id = DB_ID(N''__DB__'')) IS NOT NULL
    BACKUP LOG ' + QUOTENAME(@Db) + N' TO DISK = N''NUL'';', N'__DB__', @Db);
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Job) EXEC msdb.dbo.sp_delete_job @job_name = @Job;
DECLARE @Owner sysname = SUSER_SNAME(0x01);
EXEC msdb.dbo.sp_add_job @job_name = @Job, @owner_login_name = @Owner,
    @description = N'Log backup every minute on the instance that hosts the writable lab database.';
EXEC msdb.dbo.sp_add_jobstep @job_name = @Job, @step_name = N'Back up the log', @subsystem = N'TSQL',
    @database_name = N'master', @command = @Command;
EXEC msdb.dbo.sp_add_jobschedule @job_name = @Job, @name = N'Every minute', @freq_type = 4, @freq_interval = 1,
    @freq_subday_type = 4, @freq_subday_interval = 1;
EXEC msdb.dbo.sp_add_jobserver @job_name = @Job;
SELECT @@SERVERNAME AS Instance, @IsSecondary AS IsSecondary,
       (SELECT recovery_model_desc FROM sys.databases WHERE name = @Db) AS RecoveryModel,
       (SELECT CASE WHEN last_log_backup_lsn IS NULL THEN 0 ELSE 1 END FROM sys.database_recovery_status
        WHERE database_id = DB_ID(@Db)) AS LogChain,
       (SELECT CONVERT(int, value_in_use) FROM sys.configurations WHERE name = N'max server memory (MB)') AS MaxMemoryMb;
