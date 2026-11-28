// Multi-stream load generator and source monitor for the stress tests. Loaded with Add-Type in Windows
// PowerShell 5.1 on the domain controller, so it stays within C# 5 and .NET Framework 4.x.
using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;

namespace StressLab
{
    public class Options
    {
        public string ConnectionString;
        public int Streams = 4;
        public int RowsPerTransaction = 100;
        // Total offered rate across streams; 0 runs every stream closed-loop (next call as soon as the last commits).
        public double TransactionsPerSecond;
        public int Seconds = 300;
        public int FirstOrderId = 100000000;
        public int StreamSpan = 5000000;
        public int SampleSeconds = 5;
        public int CommandTimeoutSeconds = 30;
        public int TimelineSeconds = 30;
        // Optional single large transaction started at this offset; 0 disables it.
        public int LargeUpdateAtSeconds;
        public int LargeFromOrderId;
        public int LargeToOrderId;
        public string OutputPrefix;
    }

    class Raw
    {
        public DateTime Utc; public string Node; public int SqlCpu = -1; public int SystemIdle = -1;
        public long IoCount, IoBytes, LogBytes, LogWrites, LogStallMs, WritelogMs, WritelogCount, SyncMs, SyncCount, OrdersRows;
        public double LogUsedPct, LogSizeMb, CdcLagSeconds; public long SendQueueKb = -1, RedoQueueKb = -1;
        public int UnsyncedReplicas; public string LogReuseWait;
    }

    class Sample
    {
        public double T; public string Node; public int SqlCpu, SystemIdle; public double Iops = -1, IoMBps = -1, LogMBps = -1, LogWriteMs = -1,
            WritelogMs = -1, SyncCommitMs = -1, LogUsedPct, LogSizeMb, CdcLagSeconds, DcCpu; public long SendQueueKb, RedoQueueKb,
            OrdersRows; public int UnsyncedReplicas; public string LogReuseWait;
    }

    public class Runner
    {
        static readonly HashSet<int> Transient = new HashSet<int> { -2, 20, 53, 64, 121, 233, 258, 921, 922, 976, 978, 983, 1205,
            3906, 4060, 10053, 10054, 10060, 11001, 35374, 40613 };

        const string MonitorQuery = @"
SELECT CONVERT(varchar(64), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS Node, SYSUTCDATETIME() AS NowUtc,
  (SELECT CONVERT(int, 100.0 * SUM(CASE WHEN counter_name = N'CPU usage %' THEN cntr_value END)
          / NULLIF(MAX(CASE WHEN counter_name = N'CPU usage % base' THEN cntr_value END), 0))
     FROM sys.dm_os_performance_counters
     WHERE object_name LIKE N'%Resource Pool Stats%' AND instance_name IN (N'default', N'internal')) AS SqlCpu,
  -1 AS SystemIdle,
  (SELECT TOP (1) cntr_value FROM sys.dm_os_performance_counters
     WHERE counter_name = N'Log Bytes Flushed/sec' AND instance_name = DB_NAME()) AS LogBytes,
  f.num_of_writes AS LogWrites, f.io_stall_write_ms AS LogStallMs,
  (SELECT wait_time_ms FROM sys.dm_os_wait_stats WHERE wait_type = N'WRITELOG') AS WritelogMs,
  (SELECT waiting_tasks_count FROM sys.dm_os_wait_stats WHERE wait_type = N'WRITELOG') AS WritelogCount,
  (SELECT wait_time_ms FROM sys.dm_os_wait_stats WHERE wait_type = N'HADR_SYNC_COMMIT') AS SyncMs,
  (SELECT waiting_tasks_count FROM sys.dm_os_wait_stats WHERE wait_type = N'HADR_SYNC_COMMIT') AS SyncCount,
  l.used_log_space_in_percent AS LogUsedPct, l.total_log_size_in_bytes / 1048576.0 AS LogSizeMb,
  (SELECT log_reuse_wait_desc FROM sys.databases WHERE database_id = DB_ID()) AS LogReuseWait,
  -- cdc.lsn_time_mapping holds server local time; the lab VMs run in UTC.
  ISNULL(DATEDIFF_BIG(millisecond,
      (SELECT TOP (1) tran_end_time FROM cdc.lsn_time_mapping WITH (READPAST) ORDER BY start_lsn DESC),
      (SELECT TOP (1) CommittedAtUtc FROM dbo.LoadEvents WITH (READPAST) ORDER BY EventId DESC)), 0) / 1000.0 AS CdcLagSeconds,
  (SELECT MAX(log_send_queue_size) FROM sys.dm_hadr_database_replica_states WHERE database_id = DB_ID() AND is_local = 0) AS SendQueueKb,
  (SELECT MAX(redo_queue_size) FROM sys.dm_hadr_database_replica_states WHERE database_id = DB_ID() AND is_local = 0) AS RedoQueueKb,
  (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states
     WHERE database_id = DB_ID() AND is_local = 0 AND synchronization_state_desc <> N'SYNCHRONIZED') AS UnsyncedReplicas,
  (SELECT SUM(row_count) FROM sys.dm_db_partition_stats WHERE object_id = OBJECT_ID(N'dbo.Orders') AND index_id IN (0, 1)) AS OrdersRows,
  (SELECT SUM(num_of_reads + num_of_writes) FROM sys.dm_io_virtual_file_stats(NULL, NULL)) AS IoCount,
  (SELECT SUM(num_of_bytes_read + num_of_bytes_written) FROM sys.dm_io_virtual_file_stats(NULL, NULL)) AS IoBytes
FROM sys.dm_io_virtual_file_stats(DB_ID(), 2) AS f CROSS JOIN sys.dm_db_log_space_usage AS l;";

        readonly Options o;
        readonly Stopwatch clock = new Stopwatch();
        DateTime startUtc;
        readonly object gate = new object();
        int[] commitsPerSecond;
        readonly List<float>[] latencyMs, doneSeconds;
        long transactions, retries;
        double lastCommitMs = -1, maxGapMs, maxGapAtMs, maxOutageMs, maxOutageAtMs = -1;
        readonly Dictionary<string, long> nodes = new Dictionary<string, long>();
        readonly List<string> transitions = new List<string>();
        string lastNode;
        readonly List<Sample> samples = new List<Sample>();
        int monitorErrors;
        volatile bool stop;
        Exception fatal;
        readonly Dictionary<string, object> large = new Dictionary<string, object>();

        Runner(Options options)
        {
            o = options;
            latencyMs = new List<float>[o.Streams];
            doneSeconds = new List<float>[o.Streams];
            for (int i = 0; i < o.Streams; i++) { latencyMs[i] = new List<float>(); doneSeconds[i] = new List<float>(); }
            commitsPerSecond = new int[o.Seconds + 1200];
        }

        public static Dictionary<string, object> Run(Options options)
        {
            return new Runner(options).Execute();
        }

        static bool IsTransient(Exception ex)
        {
            for (Exception e = ex; e != null; e = e.InnerException)
            {
                SqlException sql = e as SqlException;
                if (sql != null)
                {
                    foreach (SqlError error in sql.Errors) { if (Transient.Contains(error.Number)) return true; }
                    if (sql.Class >= 20) return true;
                    // A broken connection can surface as a low-severity SqlException wrapping the socket error.
                    continue;
                }
                if (e is InvalidOperationException || e is System.ComponentModel.Win32Exception || e is IOException) return true;
            }
            return false;
        }

        string Utc(double ms) { return startUtc.AddMilliseconds(ms).ToString("HH:mm:ss.f", CultureInfo.InvariantCulture); }

        void Fail(Exception ex)
        {
            lock (gate) { if (fatal == null) fatal = ex; }
            stop = true;
        }

        bool Sleep(double seconds)
        {
            DateTime until = DateTime.UtcNow.AddSeconds(seconds);
            while (!stop && DateTime.UtcNow < until)
            {
                double left = (until - DateTime.UtcNow).TotalMilliseconds;
                Thread.Sleep((int)Math.Max(1, Math.Min(250, left)));
            }
            return !stop;
        }

        // Runs one call with retries on transient errors. Returns the first column of the first row, or null when stopped.
        object Execute(ref SqlConnection cn, Func<SqlConnection, object> call, out double outageMs, out double outageAtMs)
        {
            outageMs = 0; outageAtMs = -1;
            while (true)
            {
                double attempt = clock.Elapsed.TotalMilliseconds;
                try
                {
                    if (cn == null) { cn = new SqlConnection(o.ConnectionString); cn.Open(); }
                    object value = call(cn);
                    if (outageAtMs >= 0) outageMs = clock.Elapsed.TotalMilliseconds - outageAtMs;
                    return value;
                }
                catch (Exception ex)
                {
                    if (!IsTransient(ex)) throw;
                    Interlocked.Increment(ref retries);
                    if (outageAtMs < 0) outageAtMs = attempt;
                    if (clock.Elapsed.TotalMilliseconds - outageAtMs > 600000)
                        throw new TimeoutException("Source unavailable for 600 s: " + ex.Message, ex);
                    if (cn != null) { cn.Dispose(); cn = null; }
                    if (!Sleep(0.5)) return null;
                }
            }
        }

        void Stream(int s)
        {
            SqlConnection cn = null;
            try
            {
                double interval = o.TransactionsPerSecond > 0 ? o.Streams / o.TransactionsPerSecond : 0;
                double next = interval * s / o.Streams;
                int orderId = o.FirstOrderId + s * o.StreamSpan;
                int limit = orderId + o.StreamSpan - o.RowsPerTransaction;
                Random random = new Random(s * 7919 + o.FirstOrderId);
                while (!stop)
                {
                    if (interval > 0)
                    {
                        double wait = next - clock.Elapsed.TotalSeconds;
                        if (wait > 0 && !Sleep(wait)) break;
                        // Missed slots are skipped, so a recovering source never receives more than the offered rate.
                        next = Math.Max(next + interval, clock.Elapsed.TotalSeconds);
                    }
                    if (stop) break;
                    if (orderId > limit) throw new InvalidOperationException("Stream order range exhausted.");
                    Guid operation = Guid.NewGuid();
                    int first = orderId;
                    decimal amount = 10 + random.Next(0, 9000) / 100m;
                    double started = clock.Elapsed.TotalMilliseconds;
                    double outageMs, outageAtMs;
                    object node = Execute(ref cn, c =>
                    {
                        using (SqlCommand cmd = c.CreateCommand())
                        {
                            cmd.CommandText = "dbo.ApplyOrderBatch";
                            cmd.CommandType = CommandType.StoredProcedure;
                            cmd.CommandTimeout = o.CommandTimeoutSeconds;
                            cmd.Parameters.Add("@OperationId", SqlDbType.UniqueIdentifier).Value = operation;
                            cmd.Parameters.Add("@FirstOrderId", SqlDbType.Int).Value = first;
                            cmd.Parameters.Add("@Rows", SqlDbType.Int).Value = o.RowsPerTransaction;
                            SqlParameter p = cmd.Parameters.Add("@Amount", SqlDbType.Decimal);
                            p.Precision = 12; p.Scale = 2; p.Value = amount;
                            return cmd.ExecuteScalar();
                        }
                    }, out outageMs, out outageAtMs);
                    if (node == null) break;
                    double done = clock.Elapsed.TotalMilliseconds;
                    latencyMs[s].Add((float)(done - started));
                    doneSeconds[s].Add((float)(done / 1000));
                    Record((string)node, done, outageMs, outageAtMs);
                    orderId += o.RowsPerTransaction;
                }
            }
            catch (Exception ex) { Fail(ex); }
            finally { if (cn != null) cn.Dispose(); }
        }

        void Record(string node, double doneMs, double outageMs, double outageAtMs)
        {
            int second = (int)(doneMs / 1000);
            if (second < commitsPerSecond.Length) Interlocked.Increment(ref commitsPerSecond[second]);
            lock (gate)
            {
                transactions++;
                if (lastCommitMs >= 0 && doneMs - lastCommitMs > maxGapMs) { maxGapMs = doneMs - lastCommitMs; maxGapAtMs = lastCommitMs; }
                if (doneMs > lastCommitMs) lastCommitMs = doneMs;
                if (outageMs > maxOutageMs) { maxOutageMs = outageMs; maxOutageAtMs = outageAtMs; }
                long count;
                nodes.TryGetValue(node, out count);
                nodes[node] = count + 1;
                if (node != lastNode) { transitions.Add(Utc(doneMs) + " " + node); lastNode = node; }
            }
        }

        void Large()
        {
            SqlConnection cn = null;
            try
            {
                if (!Sleep(o.LargeUpdateAtSeconds)) return;
                Guid operation = Guid.NewGuid();
                double started = clock.Elapsed.TotalMilliseconds;
                int attempts = 0;
                double outageMs, outageAtMs;
                object result = Execute(ref cn, c =>
                {
                    attempts++;
                    using (SqlCommand cmd = c.CreateCommand())
                    {
                        cmd.CommandText = "dbo.ApplyLargeUpdate";
                        cmd.CommandType = CommandType.StoredProcedure;
                        cmd.CommandTimeout = 1800;
                        cmd.Parameters.Add("@OperationId", SqlDbType.UniqueIdentifier).Value = operation;
                        cmd.Parameters.Add("@FromOrderId", SqlDbType.Int).Value = o.LargeFromOrderId;
                        cmd.Parameters.Add("@ToOrderId", SqlDbType.Int).Value = o.LargeToOrderId;
                        using (SqlDataReader reader = cmd.ExecuteReader())
                        {
                            reader.Read();
                            return reader.GetString(0) + ":" + reader.GetInt32(1).ToString(CultureInfo.InvariantCulture);
                        }
                    }
                }, out outageMs, out outageAtMs);
                lock (gate)
                {
                    large["startUtc"] = Utc(started);
                    large["endUtc"] = Utc(clock.Elapsed.TotalMilliseconds);
                    large["seconds"] = Math.Round((clock.Elapsed.TotalMilliseconds - started) / 1000, 1);
                    large["attempts"] = attempts;
                    large["result"] = result == null ? "stopped" : (string)result;
                }
            }
            catch (Exception ex) { lock (gate) { large["error"] = ex.GetBaseException().Message; } }
            finally { if (cn != null) cn.Dispose(); }
        }

        static long Long(object v) { return v == DBNull.Value || v == null ? 0 : Convert.ToInt64(v, CultureInfo.InvariantCulture); }
        static double Dbl(object v) { return v == DBNull.Value || v == null ? 0 : Convert.ToDouble(v, CultureInfo.InvariantCulture); }

        void Monitor()
        {
            SqlConnectionStringBuilder b = new SqlConnectionStringBuilder(o.ConnectionString);
            b.ApplicationName = "StressLabMonitor";
            b.ConnectTimeout = 5;
            SqlConnection cn = null;
            PerformanceCounter cpu = null;
            try { cpu = new PerformanceCounter("Processor", "% Processor Time", "_Total"); cpu.NextValue(); } catch { cpu = null; }
            Raw prev = null;
            while (Sleep(o.SampleSeconds))
            {
                try
                {
                    if (cn == null) { cn = new SqlConnection(b.ConnectionString); cn.Open(); }
                    Raw r = new Raw();
                    using (SqlCommand cmd = cn.CreateCommand())
                    {
                        cmd.CommandText = MonitorQuery;
                        cmd.CommandTimeout = 10;
                        using (SqlDataReader x = cmd.ExecuteReader())
                        {
                            x.Read();
                            r.Node = x.GetString(0); r.Utc = x.GetDateTime(1);
                            r.SqlCpu = x.IsDBNull(2) ? -1 : x.GetInt32(2); r.SystemIdle = x.IsDBNull(3) ? -1 : x.GetInt32(3);
                            r.LogBytes = Long(x[4]); r.LogWrites = Long(x[5]); r.LogStallMs = Long(x[6]);
                            r.WritelogMs = Long(x[7]); r.WritelogCount = Long(x[8]); r.SyncMs = Long(x[9]); r.SyncCount = Long(x[10]);
                            r.LogUsedPct = Dbl(x[11]); r.LogSizeMb = Dbl(x[12]); r.LogReuseWait = x.IsDBNull(13) ? "" : x.GetString(13);
                            r.CdcLagSeconds = Math.Max(0, Dbl(x[14]));
                            r.SendQueueKb = x.IsDBNull(15) ? -1 : Long(x[15]); r.RedoQueueKb = x.IsDBNull(16) ? -1 : Long(x[16]);
                            r.UnsyncedReplicas = (int)Long(x[17]); r.OrdersRows = Long(x[18]); r.IoCount = Long(x[19]); r.IoBytes = Long(x[20]);
                        }
                    }
                    Sample s = new Sample();
                    s.T = Math.Round(clock.Elapsed.TotalSeconds, 1); s.Node = r.Node; s.SqlCpu = r.SqlCpu; s.SystemIdle = r.SystemIdle;
                    s.LogUsedPct = Math.Round(r.LogUsedPct, 1); s.LogSizeMb = Math.Round(r.LogSizeMb); s.CdcLagSeconds = Math.Round(r.CdcLagSeconds, 1);
                    s.SendQueueKb = r.SendQueueKb; s.RedoQueueKb = r.RedoQueueKb; s.UnsyncedReplicas = r.UnsyncedReplicas;
                    s.OrdersRows = r.OrdersRows; s.LogReuseWait = r.LogReuseWait;
                    s.DcCpu = cpu == null ? -1 : Math.Round(cpu.NextValue(), 1);
                    // Cumulative counters restart with the instance; deltas are only valid on the same node.
                    if (prev != null && prev.Node == r.Node)
                    {
                        double seconds = (r.Utc - prev.Utc).TotalSeconds;
                        if (seconds > 0)
                        {
                            s.LogMBps = Math.Round((r.LogBytes - prev.LogBytes) / seconds / 1048576, 2);
                            s.Iops = Math.Round((r.IoCount - prev.IoCount) / seconds);
                            s.IoMBps = Math.Round((r.IoBytes - prev.IoBytes) / seconds / 1048576, 1);
                        }
                        long writes = r.LogWrites - prev.LogWrites;
                        if (writes > 0) s.LogWriteMs = Math.Round((double)(r.LogStallMs - prev.LogStallMs) / writes, 2);
                        long waits = r.WritelogCount - prev.WritelogCount;
                        if (waits > 0) s.WritelogMs = Math.Round((double)(r.WritelogMs - prev.WritelogMs) / waits, 2);
                        long syncs = r.SyncCount - prev.SyncCount;
                        if (syncs > 0) s.SyncCommitMs = Math.Round((double)(r.SyncMs - prev.SyncMs) / syncs, 2);
                    }
                    prev = r;
                    lock (gate) { samples.Add(s); }
                }
                catch (Exception)
                {
                    Interlocked.Increment(ref monitorErrors);
                    if (cn != null) { cn.Dispose(); cn = null; }
                    prev = null;
                }
            }
            if (cn != null) cn.Dispose();
            if (cpu != null) cpu.Dispose();
        }

        static double Percentile(List<float> sorted, double p)
        {
            if (sorted.Count == 0) return -1;
            int index = (int)Math.Ceiling(p * sorted.Count) - 1;
            return Math.Round(sorted[Math.Max(0, Math.Min(sorted.Count - 1, index))], 1);
        }

        Dictionary<string, object> Execute()
        {
            startUtc = DateTime.UtcNow;
            clock.Start();
            List<Thread> threads = new List<Thread>();
            for (int i = 0; i < o.Streams; i++)
            {
                int s = i;
                threads.Add(new Thread(() => Stream(s)) { IsBackground = true });
            }
            Thread monitor = new Thread(Monitor) { IsBackground = true };
            threads.Add(monitor);
            if (o.LargeUpdateAtSeconds > 0) threads.Add(new Thread(Large) { IsBackground = true });
            foreach (Thread t in threads) t.Start();
            Sleep(o.Seconds);
            stop = true;
            foreach (Thread t in threads) t.Join(TimeSpan.FromSeconds(o.CommandTimeoutSeconds + 60));
            double elapsed = clock.Elapsed.TotalSeconds;

            List<float> all = new List<float>();
            for (int i = 0; i < o.Streams; i++) all.AddRange(latencyMs[i]);
            all.Sort();
            Dictionary<string, object> r = new Dictionary<string, object>();
            r["startUtc"] = startUtc.ToString("o", CultureInfo.InvariantCulture);
            r["streams"] = o.Streams; r["rowsPerTx"] = o.RowsPerTransaction; r["offeredTps"] = o.TransactionsPerSecond;
            r["seconds"] = Math.Round(elapsed, 1);
            r["transactions"] = transactions;
            r["tps"] = Math.Round(transactions / Math.Max(1, (double)o.Seconds), 1);
            // Per transaction: Rows inserts, Rows updates, Rows/4 deletes, plus the event row.
            r["rowChangesPerSec"] = Math.Round(transactions * (2.25 * o.RowsPerTransaction + 1) / Math.Max(1, (double)o.Seconds));
            r["latencyMs"] = string.Format(CultureInfo.InvariantCulture, "p50={0} p95={1} p99={2} max={3}",
                Percentile(all, 0.5), Percentile(all, 0.95), Percentile(all, 0.99), Percentile(all, 1));
            r["retries"] = retries;
            r["maxClientOutageMs"] = Math.Round(maxOutageMs);
            r["maxOutageStartUtc"] = maxOutageAtMs >= 0 ? Utc(maxOutageAtMs) : "";
            r["maxCommitGapMs"] = Math.Round(maxGapMs);
            r["maxCommitGapStartUtc"] = lastCommitMs >= 0 ? Utc(maxGapAtMs) : "";
            r["nodes"] = string.Join(",", nodes.Select(kv => kv.Key + "=" + kv.Value));
            r["ownerChanges"] = string.Join(" | ", transitions);
            if (large.Count > 0) r["largeTransaction"] = large;
            if (fatal != null) r["error"] = fatal.GetBaseException().Message;

            List<Sample> ss;
            lock (gate) { ss = samples.ToList(); }
            Func<IEnumerable<double>, double> max = v => { List<double> l = v.ToList(); return l.Count == 0 ? -1 : Math.Round(l.Max(), 1); };
            Func<IEnumerable<double>, double> avg = v => { List<double> l = v.ToList(); return l.Count == 0 ? -1 : Math.Round(l.Average(), 1); };
            r["server"] = string.Format(CultureInfo.InvariantCulture,
                "sqlCpu avg={0} max={1}; iops avg={17} max={18}; ioMBps avg={19} max={20}; logMBps avg={2} max={3}; logWriteMs avg={4}; writelogMs avg={5}; syncCommitMs avg={6}; " +
                "logUsedPct max={7}; logSizeMb max={8}; cdcLagS max={9}; sendQueueKb max={10}; redoQueueKb max={11}; dcCpu avg={12} max={13}; " +
                "ordersRows={14}; samples={15}; monitorErrors={16}",
                avg(ss.Where(x => x.SqlCpu >= 0).Select(x => (double)x.SqlCpu)), max(ss.Where(x => x.SqlCpu >= 0).Select(x => (double)x.SqlCpu)),
                avg(ss.Where(x => x.LogMBps >= 0).Select(x => x.LogMBps)), max(ss.Where(x => x.LogMBps >= 0).Select(x => x.LogMBps)),
                avg(ss.Where(x => x.LogWriteMs >= 0).Select(x => x.LogWriteMs)), avg(ss.Where(x => x.WritelogMs >= 0).Select(x => x.WritelogMs)),
                avg(ss.Where(x => x.SyncCommitMs >= 0).Select(x => x.SyncCommitMs)),
                max(ss.Select(x => x.LogUsedPct)), max(ss.Select(x => x.LogSizeMb)), max(ss.Select(x => x.CdcLagSeconds)),
                max(ss.Select(x => (double)x.SendQueueKb)), max(ss.Select(x => (double)x.RedoQueueKb)),
                avg(ss.Where(x => x.DcCpu >= 0).Select(x => x.DcCpu)), max(ss.Where(x => x.DcCpu >= 0).Select(x => x.DcCpu)),
                ss.Count > 0 ? ss[ss.Count - 1].OrdersRows : -1, ss.Count, monitorErrors,
                avg(ss.Where(x => x.Iops >= 0).Select(x => x.Iops)), max(ss.Where(x => x.Iops >= 0).Select(x => x.Iops)),
                avg(ss.Where(x => x.IoMBps >= 0).Select(x => x.IoMBps)), max(ss.Where(x => x.IoMBps >= 0).Select(x => x.IoMBps)));
            r["logReuseWaits"] = string.Join(",", ss.Select(x => x.LogReuseWait).Distinct());

            // Compact timeline for the 4 KB Run Command output: per bucket, start second, commits/s, p95 latency,
            // max SQL CPU, max CDC lag, max log used %, max send and redo queue (KB), last node.
            List<string> timeline = new List<string>();
            int bucket = Math.Max(5, o.TimelineSeconds);
            for (int start = 0; start < o.Seconds; start += bucket)
            {
                int end = start + bucket;
                int commits = 0;
                for (int sec = start; sec < end && sec < commitsPerSecond.Length; sec++) commits += commitsPerSecond[sec];
                List<float> lat = new List<float>();
                for (int i = 0; i < o.Streams; i++)
                    for (int k = 0; k < doneSeconds[i].Count; k++)
                        if (doneSeconds[i][k] >= start && doneSeconds[i][k] < end) lat.Add(latencyMs[i][k]);
                lat.Sort();
                List<Sample> b = ss.Where(x => x.T >= start && x.T < end).ToList();
                timeline.Add(string.Format(CultureInfo.InvariantCulture, "{0} {1} {2} {3} {4} {5} {6}/{7} {8}",
                    start, Math.Round(commits / (double)bucket, 1), Percentile(lat, 0.95),
                    b.Count == 0 ? -1 : b.Max(x => x.SqlCpu), b.Count == 0 ? -1 : b.Max(x => x.CdcLagSeconds),
                    b.Count == 0 ? -1 : b.Max(x => x.LogUsedPct), b.Count == 0 ? -1 : b.Max(x => x.SendQueueKb),
                    b.Count == 0 ? -1 : b.Max(x => x.RedoQueueKb), b.Count == 0 ? "-" : b[b.Count - 1].Node));
            }
            r["timeline"] = timeline;
            if (!string.IsNullOrEmpty(o.OutputPrefix)) WriteFiles(ss);
            return r;
        }

        void WriteFiles(List<Sample> ss)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(o.OutputPrefix));
            StringBuilder b = new StringBuilder("t,node,sqlCpu,iops,ioMBps,logMBps,logWriteMs,writelogMs,syncCommitMs,logUsedPct,logSizeMb,cdcLagS,sendQueueKb,redoQueueKb,unsynced,ordersRows,logReuseWait,dcCpu\n");
            foreach (Sample s in ss)
                b.AppendLine(string.Format(CultureInfo.InvariantCulture, "{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},{10},{11},{12},{13},{14},{15},{16}",
                    s.T, s.Node, s.SqlCpu, s.Iops + "," + s.IoMBps, s.LogMBps, s.LogWriteMs, s.WritelogMs, s.SyncCommitMs, s.LogUsedPct, s.LogSizeMb,
                    s.CdcLagSeconds, s.SendQueueKb, s.RedoQueueKb, s.UnsyncedReplicas, s.OrdersRows, s.LogReuseWait, s.DcCpu));
            File.WriteAllText(o.OutputPrefix + "-samples.csv", b.ToString());
            StringBuilder c = new StringBuilder("second,commits\n");
            for (int i = 0; i < commitsPerSecond.Length; i++)
                if (i < o.Seconds || commitsPerSecond[i] > 0) c.AppendLine(i + "," + commitsPerSecond[i]);
            File.WriteAllText(o.OutputPrefix + "-seconds.csv", c.ToString());
        }
    }
}
