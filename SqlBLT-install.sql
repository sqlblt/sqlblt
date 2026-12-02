/* =====================================================================================================================
       ____        _ ____  _   _____
      / ___|  __ _| | __ )| | |_   _|
      \___ \ / _` | |  _ \| |   | |
       ___) | (_| | | |_) | |___| |
      |____/ \__, |_|____/|_____|_|
                |_|          20261130.1.2
   
   SqlBLT logs blocking and long running query requests for SQL Server versions 2016+.
   
   Every 10 seconds (configurable) SqlBLT logs query requests that are:
    "B" - Blocked by another request
    "L" - Long running queries (not involved in blocking)
    "T" - Top blockers (head of a blocking chain)
    
   SqlBLT logs requests that are waiting, for what, for how long, including statement text and query plans (as reusable templates), CPU utilisation, reads, writes and wait time.

   Queries and plans are de-parameterised locally into template form by efficient In-Memory Natively Compiled Functions, allowing aggregation by de-parameterised templates rather than unique queries and plans. The In-Memory Natively Compiled Functions may take minutes to compile when the setup script is run.

   The SqlBLT samples gathered are aggregated by second, minute, hour and day over configurable dimensions. Configurable retention policies define how long raw and aggregate data is retained.

   SqlBLT also gathers performance metrics (every 10 seconds by default) for correlation with the BLT data, including wait statistics, SQL Server performance counters, CPU, memory, schedulers, sessions, tempdb, and file IO per database.

   A TSQL script installs SqlBLT into the database you are connected to: a schema named SqlBLT with its tables, table types, views, functions, procedures and trigger; a schema named SqlBLTPortal with the read-only report procedures that the SqlBLT Portal calls; and the database role SqlBLT_Reader, which may execute them. 

   Three SQL Server Agent jobs are also created, all owned by sa:
    * SqlBLT_Collector (runs every 10 seconds)
    * SqlBLT_Metrics (runs every 10 seconds)
    * SqlBLT_Aggregate (runs every 10 minutes: aggregation of the samples and the metrics, and partition based archiving once daily)

   Requirements
    * SQL Server 2016 or later, Azure SQL Managed Instance, or Azure SQL Database. Azure SQL Database has no SQL Server Agent, so you must create and schedule the jobs yourself.

   ===================================================================================================================== */
set nocount on;
set quoted_identifier on;
go
declare @DropExistingObjects bit = 0;   -- 1 = drop an existing installation (its objects, partition schemes and functions, jobs and captured data) before creating

/* ===== SECTION 1: VALIDATION ===== */
begin
/* The installer's helper #sqlblt_run: a section's batch reads its own text from sys.dm_exec_sql_text and passes it with a
   module name; the helper cuts the lines between the start marker of that name and the end marker out of the text and executes
   them as a batch of their own, which CREATE VIEW, FUNCTION, PROCEDURE and TRIGGER require. The module text stays readable in
   this script inside a block comment. The markers are searched under one binary collation, so the batch text (the server's
   collation) and the names (the database's) never conflict. Session-scoped; dropped by section 10. Run the script as plain
   batches (SSMS, sqlcmd, Azure Data Studio). */
if object_id('tempdb..#sqlblt_run') is not null drop procedure #sqlblt_run;
exec (N'create procedure #sqlblt_run @batch nvarchar(max), @name sysname as
begin
   set nocount on;
   declare @p int = charindex((N''/*[[ '' + @name + N'' ]]'') collate Latin1_General_BIN2, @batch collate Latin1_General_BIN2), @q int, @s nvarchar(max), @e nvarchar(2048);
   if @p > 0 set @p = charindex(nchar(10) collate Latin1_General_BIN2, @batch collate Latin1_General_BIN2, @p);
   if @p > 0 set @q = charindex(N'']]*/'' collate Latin1_General_BIN2, @batch collate Latin1_General_BIN2, @p);
   if isnull(@q, 0) = 0 begin raiserror(''SqlBLT installer: block %s not found in the batch'', 16, 1, @name); return; end
   set @s = substring(@batch, @p + 1, @q - @p - 1);
   begin try exec (@s); end try
   begin catch set @e = error_message(); raiserror(''SqlBLT installer: block %s failed: %s'', 16, 1, @name, @e); end catch
end');
/* Pre-state: the schemas SqlBLT and SqlBLTPortal, the nine partition functions and schemes and jobs SqlBLT_Collector and SqlBLT_Aggregate must not exist. With
   @DropExistingObjects = 1 those of them that exist are dropped by section 2 instead, with every object of the schema and all
   captured data, and the script creates everything anew. #sqlblt_install carries the outcome to the later batches. */
if object_id('tempdb..#sqlblt_install') is not null drop table #sqlblt_install;
create table #sqlblt_install (aborted bit not null, drop_existing bit not null, outcome varchar(60) collate database_default not null);
insert #sqlblt_install values (1, 0, 'aborted: the validation did not complete');
declare @why nvarchar(1200) = N'', @found nvarchar(1000) = N'', @jobs int = 0, @jobs2 int = 0, @jobs3 int = 0;
declare @pn table (fn sysname not null, ps sysname not null);
insert @pn values (N'pfSqlBLT', N'psSqlBLT'), (N'pfSqlBLTSecond', N'psSqlBLTSecond'), (N'pfSqlBLTMinute', N'psSqlBLTMinute'), (N'pfSqlBLTHour', N'psSqlBLTHour'), (N'pfSqlBLTDay', N'psSqlBLTDay'), (N'pfSqlBLTMetric', N'psSqlBLTMetric'), (N'pfSqlBLTMetricMinute', N'psSqlBLTMetricMinute'), (N'pfSqlBLTMetricHour', N'psSqlBLTMetricHour'), (N'pfSqlBLTMetricDay', N'psSqlBLTMetricDay');
if schema_id('SqlBLT') is not null set @found += N' schema SqlBLT;';
if schema_id('SqlBLTPortal') is not null set @found += N' schema SqlBLTPortal;';
select @found += N' partition scheme ' + p.ps + N';' from @pn p where exists (select 1 from sys.partition_schemes x where x.name = p.ps);
select @found += N' partition function ' + p.fn + N';' from @pn p where exists (select 1 from sys.partition_functions x where x.name = p.fn);
if convert(int, serverproperty('EngineEdition')) <> 5                                               -- 5 = Azure SQL Database: no SQL Server Agent
begin try
   exec sp_executesql N'select @c = count(*) from msdb.dbo.sysjobs where name = N''SqlBLT_Collector''; select @a = count(*) from msdb.dbo.sysjobs where name = N''SqlBLT_Aggregate''; select @m = count(*) from msdb.dbo.sysjobs where name = N''SqlBLT_Metrics'';', N'@c int output, @a int output, @m int output', @c = @jobs output, @a = @jobs2 output, @m = @jobs3 output;
   if @jobs > 0 set @found += N' job SqlBLT_Collector;';
   if @jobs2 > 0 set @found += N' job SqlBLT_Aggregate;';
   if @jobs3 > 0 set @found += N' job SqlBLT_Metrics;';
end try
begin catch
   set @why += N' msdb.dbo.sysjobs cannot be read (' + error_message() + N');';
end catch
if @found <> N'' and @DropExistingObjects = 0 set @why += N' existing:' + @found + N' set @DropExistingObjects = 1 to drop them;';
if @why <> N''
begin
   update #sqlblt_install set aborted = 1, drop_existing = 0, outcome = 'aborted: nothing created';
   raiserror('Pre-state check failed:%s', 16, 1, @why);
   set noexec on;
end
else
begin
   update #sqlblt_install set aborted = 0, drop_existing = @DropExistingObjects, outcome = 'created';
   if @found <> N'' print N'Existing, dropped by section 2:' + @found;
end
end
go
/* a validation that did not run to its end left the abort flag set: nothing below runs */
if (select aborted from #sqlblt_install) = 1 set noexec on;
go

/* ===== SECTION 2: DROP EXISTING OBJECTS (optional) ===== */
begin
/* Runs only when section 1 was given @DropExistingObjects = 1: drops jobs SqlBLT_Collector, SqlBLT_Aggregate and SqlBLT_Metrics, the objects of a
   SqlBLT installation in dependency order, the report objects and the schema SqlBLTPortal, schema SqlBLT, the partition schemes and
   functions. An object in the
   schema that none of those versions created stops the script, as does any failure. A memory-optimized filegroup added by an
   earlier installation stays (before SQL Server 2025 it cannot be removed) and section 6 reuses it. */
if (select drop_existing from #sqlblt_install) = 1
begin
   declare @left nvarchar(max), @n int = 0, @jobs int = 0, @msg nvarchar(2048);
   begin try
      if convert(int, serverproperty('EngineEdition')) <> 5
      begin
         exec sp_executesql N'select @n = count(*) from msdb.dbo.sysjobs where name in (N''SqlBLT_Collector'', N''SqlBLT_Aggregate''); if exists (select 1 from msdb.dbo.sysjobs where name = N''SqlBLT_Collector'') exec msdb.dbo.sp_delete_job @job_name = N''SqlBLT_Collector''; if exists (select 1 from msdb.dbo.sysjobs where name = N''SqlBLT_Aggregate'') exec msdb.dbo.sp_delete_job @job_name = N''SqlBLT_Aggregate''; if exists (select 1 from msdb.dbo.sysjobs where name = N''SqlBLT_Metrics'') begin exec msdb.dbo.sp_delete_job @job_name = N''SqlBLT_Metrics''; set @n += 1; end', N'@n int output', @n = @jobs output;
         set @n += @jobs;
      end
      /* the foreign keys of the SqlBLT tables first, so that the tables drop in the order below */
      while 1 = 1
      begin
         select top (1) @msg = N'alter table SqlBLT.' + quotename(object_name(parent_object_id)) + N' drop constraint ' + quotename(name) + N';' from sys.foreign_keys where schema_id = schema_id('SqlBLT');
         if @@rowcount = 0 break;
         exec (@msg);
      end
      /* the report objects and their schema; the role SqlBLT_Reader and its members stay */
      if object_id('SqlBLTPortal.portal_report', 'P') is not null begin drop procedure SqlBLTPortal.portal_report; set @n += 1; end
      if object_id('SqlBLTPortal.portal_hierarchies', 'P') is not null begin drop procedure SqlBLTPortal.portal_hierarchies; set @n += 1; end
      if object_id('SqlBLTPortal.portal_names', 'P') is not null begin drop procedure SqlBLTPortal.portal_names; set @n += 1; end
      if object_id('SqlBLTPortal.portal_statement', 'P') is not null begin drop procedure SqlBLTPortal.portal_statement; set @n += 1; end
      if object_id('SqlBLTPortal.portal_request', 'P') is not null begin drop procedure SqlBLTPortal.portal_request; set @n += 1; end
      if object_id('SqlBLTPortal.portal_text', 'P') is not null begin drop procedure SqlBLTPortal.portal_text; set @n += 1; end
      if object_id('SqlBLTPortal.portal_plan', 'P') is not null begin drop procedure SqlBLTPortal.portal_plan; set @n += 1; end
      if object_id('SqlBLTPortal.portal_metrics', 'P') is not null begin drop procedure SqlBLTPortal.portal_metrics; set @n += 1; end
      if object_id('SqlBLTPortal.portal_capture', 'P') is not null begin drop procedure SqlBLTPortal.portal_capture; set @n += 1; end
      if object_id('SqlBLTPortal.portal_qplan_warnings', 'P') is not null begin drop procedure SqlBLTPortal.portal_qplan_warnings; set @n += 1; end
      if object_id('SqlBLTPortal.portal_version', 'P') is not null begin drop procedure SqlBLTPortal.portal_version; set @n += 1; end
      if type_id('SqlBLTPortal.portal_ids') is not null begin drop type SqlBLTPortal.portal_ids; set @n += 1; end
      if type_id('SqlBLTPortal.portal_metric_keys') is not null begin drop type SqlBLTPortal.portal_metric_keys; set @n += 1; end
      if type_id('SqlBLTPortal.portal_text_filters') is not null begin drop type SqlBLTPortal.portal_text_filters; set @n += 1; end
      select @left = isnull(@left + N', ', N'') + lower(o.type_desc) + N' ' + o.name from sys.objects o where o.schema_id = schema_id('SqlBLTPortal') and o.parent_object_id = 0;
      select @left = isnull(@left + N', ', N'') + N'type ' + t.name from sys.table_types t where t.schema_id = schema_id('SqlBLTPortal');
      if @left is not null raiserror('schema SqlBLTPortal holds objects no SqlBLT version created: %s', 16, 1, @left);
      if schema_id('SqlBLTPortal') is not null begin drop schema SqlBLTPortal; set @n += 1; end
      if object_id('SqlBLT.sessions', 'V') is not null begin drop view SqlBLT.sessions; set @n += 1; end                   -- its trigger goes with it
      if object_id('SqlBLT.aggregate_second', 'V') is not null begin drop view SqlBLT.aggregate_second; set @n += 1; end
      if object_id('SqlBLT.aggregate_minute', 'V') is not null begin drop view SqlBLT.aggregate_minute; set @n += 1; end
      if object_id('SqlBLT.aggregate_hour', 'V') is not null begin drop view SqlBLT.aggregate_hour; set @n += 1; end
      if object_id('SqlBLT.aggregate_day', 'V') is not null begin drop view SqlBLT.aggregate_day; set @n += 1; end
      if object_id('SqlBLT.Collect', 'P') is not null begin drop procedure SqlBLT.Collect; set @n += 1; end
      if object_id('SqlBLT.load_sessions', 'P') is not null begin drop procedure SqlBLT.load_sessions; set @n += 1; end
      if object_id('SqlBLT.MaintainPartitions', 'P') is not null begin drop procedure SqlBLT.MaintainPartitions; set @n += 1; end
      if object_id('SqlBLT.SetForeignKeys', 'P') is not null begin drop procedure SqlBLT.SetForeignKeys; set @n += 1; end
      if object_id('SqlBLT.CollectMetrics', 'P') is not null begin drop procedure SqlBLT.CollectMetrics; set @n += 1; end
      if object_id('SqlBLT.AggregateMetrics', 'P') is not null begin drop procedure SqlBLT.AggregateMetrics; set @n += 1; end
      if object_id('SqlBLT.metric_agg_rows', 'U') is not null begin drop table SqlBLT.metric_agg_rows; set @n += 1; end           -- the memory-optimized work tables of SqlBLT.AggregateMetrics
      if object_id('SqlBLT.metric_agg_polls', 'U') is not null begin drop table SqlBLT.metric_agg_polls; set @n += 1; end
      if object_id('SqlBLT.metric_base', 'U') is not null begin drop table SqlBLT.metric_base; set @n += 1; end
      if object_id('SqlBLT.metric_minute', 'U') is not null begin drop table SqlBLT.metric_minute; set @n += 1; end
      if object_id('SqlBLT.metric_hour', 'U') is not null begin drop table SqlBLT.metric_hour; set @n += 1; end
      if object_id('SqlBLT.metric_day', 'U') is not null begin drop table SqlBLT.metric_day; set @n += 1; end
      if object_id('SqlBLT.metric_state', 'U') is not null begin drop table SqlBLT.metric_state; set @n += 1; end
      if object_id('SqlBLT.metric_scope', 'U') is not null begin drop table SqlBLT.metric_scope; set @n += 1; end
      if object_id('SqlBLT.metric_wait_skip', 'U') is not null begin drop table SqlBLT.metric_wait_skip; set @n += 1; end
      if object_id('SqlBLT.metric', 'U') is not null begin drop table SqlBLT.metric; set @n += 1; end
      if object_id('SqlBLT.log_metrics', 'U') is not null begin drop table SqlBLT.log_metrics; set @n += 1; end
      if object_id('SqlBLT.log_metrics_aggregate', 'U') is not null begin drop table SqlBLT.log_metrics_aggregate; set @n += 1; end
      if object_id('SqlBLT.log_metrics_error', 'U') is not null begin drop table SqlBLT.log_metrics_error; set @n += 1; end
      if object_id('SqlBLT.Aggregate', 'P') is not null begin drop procedure SqlBLT.Aggregate; set @n += 1; end
      if type_id('SqlBLT.sessions_rows') is not null begin drop type SqlBLT.sessions_rows; set @n += 1; end
      if object_id('SqlBLT.fnParseQPlan_InMem', 'FN') is not null begin drop function SqlBLT.fnParseQPlan_InMem; set @n += 1; end   -- the plan parsers are schema-bound to the SQL parsers: first
      if object_id('SqlBLT.fnParseQPlan_Interp', 'FN') is not null begin drop function SqlBLT.fnParseQPlan_Interp; set @n += 1; end
      if object_id('SqlBLT.fnParseSQL', 'TF') is not null begin drop function SqlBLT.fnParseSQL; set @n += 1; end
      if object_id('SqlBLT.fnParseSQLJson_InMem', 'FN') is not null begin drop function SqlBLT.fnParseSQLJson_InMem; set @n += 1; end
      if object_id('SqlBLT.fnParseSQLJson_Interp', 'FN') is not null begin drop function SqlBLT.fnParseSQLJson_Interp; set @n += 1; end
      if object_id('SqlBLT.session_base', 'U') is not null begin drop table SqlBLT.session_base; set @n += 1; end
      if object_id('SqlBLT.log_capture', 'U') is not null begin drop table SqlBLT.log_capture; set @n += 1; end
      if object_id('SqlBLT.log_capture_error', 'U') is not null begin drop table SqlBLT.log_capture_error; set @n += 1; end
      if object_id('SqlBLT.request_state', 'U') is not null begin drop table SqlBLT.request_state; set @n += 1; end
      if object_id('SqlBLT.log_maintenance_partition', 'U') is not null begin drop table SqlBLT.log_maintenance_partition; set @n += 1; end
      if object_id('SqlBLT.size_partition', 'U') is not null begin drop table SqlBLT.size_partition; set @n += 1; end
      if object_id('SqlBLT.size_table', 'U') is not null begin drop table SqlBLT.size_table; set @n += 1; end
      if object_id('SqlBLT.size_object', 'U') is not null begin drop table SqlBLT.size_object; set @n += 1; end
      if object_id('SqlBLT.size_type', 'U') is not null begin drop table SqlBLT.size_type; set @n += 1; end
      if object_id('SqlBLT.config_partition', 'U') is not null begin drop table SqlBLT.config_partition; set @n += 1; end
      if object_id('SqlBLT.config_setting', 'U') is not null begin drop table SqlBLT.config_setting; set @n += 1; end
      if object_id('SqlBLT.log_maintenance', 'U') is not null begin drop table SqlBLT.log_maintenance; set @n += 1; end
      if object_id('SqlBLT.ref_query_qplan_attribute', 'U') is not null begin drop table SqlBLT.ref_query_qplan_attribute; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_att_no_statistics', 'U') is not null begin drop table SqlBLT.ref_qplan_att_no_statistics; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_att_convert', 'U') is not null begin drop table SqlBLT.ref_qplan_att_convert; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_att_unmatched_index', 'U') is not null begin drop table SqlBLT.ref_qplan_att_unmatched_index; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_convert', 'U') is not null begin drop table SqlBLT.ref_qplan_convert; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_column', 'U') is not null begin drop table SqlBLT.ref_qplan_column; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_index', 'U') is not null begin drop table SqlBLT.ref_qplan_index; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_time', 'U') is not null begin drop table SqlBLT.ref_qplan_time; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_attribute', 'U') is not null begin drop table SqlBLT.ref_qplan_attribute; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_value', 'U') is not null begin drop table SqlBLT.ref_qplan_value; set @n += 1; end
      if object_id('SqlBLT.ref_query_missing_index', 'U') is not null begin drop table SqlBLT.ref_query_missing_index; set @n += 1; end
      if object_id('SqlBLT.ref_missing_index', 'U') is not null begin drop table SqlBLT.ref_missing_index; set @n += 1; end
      if object_id('SqlBLT.ref_counts', 'U') is not null begin drop table SqlBLT.ref_counts; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_hash', 'U') is not null begin drop table SqlBLT.ref_qplan_hash; set @n += 1; end
      if object_id('SqlBLT.ref_qplan_key', 'U') is not null begin drop table SqlBLT.ref_qplan_key; set @n += 1; end
      if object_id('SqlBLT.ref_qplan', 'U') is not null begin drop table SqlBLT.ref_qplan; set @n += 1; end
      if object_id('SqlBLT.ref_sqltext_key', 'U') is not null begin drop table SqlBLT.ref_sqltext_key; set @n += 1; end
      if object_id('SqlBLT.ref_sqltext', 'U') is not null begin drop table SqlBLT.ref_sqltext; set @n += 1; end
      if object_id('SqlBLT.ref_value', 'U') is not null begin drop table SqlBLT.ref_value; set @n += 1; end
      if object_id('SqlBLT.ref_type', 'U') is not null begin drop table SqlBLT.ref_type; set @n += 1; end
      if object_id('SqlBLT.agg_second', 'U') is not null begin drop table SqlBLT.agg_second; set @n += 1; end
      if object_id('SqlBLT.agg_minute', 'U') is not null begin drop table SqlBLT.agg_minute; set @n += 1; end
      if object_id('SqlBLT.agg_hour', 'U') is not null begin drop table SqlBLT.agg_hour; set @n += 1; end
      if object_id('SqlBLT.agg_day', 'U') is not null begin drop table SqlBLT.agg_day; set @n += 1; end
      if object_id('SqlBLT.ref_request', 'U') is not null begin drop table SqlBLT.ref_request; set @n += 1; end
      if object_id('SqlBLT.agg_set', 'U') is not null begin drop table SqlBLT.agg_set; set @n += 1; end
      if object_id('SqlBLT.agg_dimension', 'U') is not null begin drop table SqlBLT.agg_dimension; set @n += 1; end
      if object_id('SqlBLT.log_aggregate', 'U') is not null begin drop table SqlBLT.log_aggregate; set @n += 1; end
      if object_id('SqlBLT.config_version', 'U') is not null begin drop table SqlBLT.config_version; set @n += 1; end
      select @left = isnull(@left + N', ', N'') + lower(o.type_desc) + N' ' + o.name from sys.objects o where o.schema_id = schema_id('SqlBLT') and o.parent_object_id = 0;
      select @left = isnull(@left + N', ', N'') + N'type ' + t.name from sys.table_types t where t.schema_id = schema_id('SqlBLT');
      if @left is not null raiserror('schema SqlBLT holds objects no SqlBLT version created: %s', 16, 1, @left);
      if schema_id('SqlBLT') is not null begin drop schema SqlBLT; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLT') begin drop partition scheme psSqlBLT; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLT') begin drop partition function pfSqlBLT; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTSecond') begin drop partition scheme psSqlBLTSecond; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTSecond') begin drop partition function pfSqlBLTSecond; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTMinute') begin drop partition scheme psSqlBLTMinute; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTMinute') begin drop partition function pfSqlBLTMinute; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTHour') begin drop partition scheme psSqlBLTHour; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTHour') begin drop partition function pfSqlBLTHour; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTDay') begin drop partition scheme psSqlBLTDay; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTDay') begin drop partition function pfSqlBLTDay; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTMetric') begin drop partition scheme psSqlBLTMetric; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTMetric') begin drop partition function pfSqlBLTMetric; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTMetricMinute') begin drop partition scheme psSqlBLTMetricMinute; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTMetricMinute') begin drop partition function pfSqlBLTMetricMinute; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTMetricHour') begin drop partition scheme psSqlBLTMetricHour; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTMetricHour') begin drop partition function pfSqlBLTMetricHour; set @n += 1; end
      if exists (select 1 from sys.partition_schemes where name = N'psSqlBLTMetricDay') begin drop partition scheme psSqlBLTMetricDay; set @n += 1; end
      if exists (select 1 from sys.partition_functions where name = N'pfSqlBLTMetricDay') begin drop partition function pfSqlBLTMetricDay; set @n += 1; end
      print N'Existing installation dropped: ' + convert(nvarchar(10), @n) + N' objects';
   end try
   begin catch
      set @msg = error_message();
      update #sqlblt_install set aborted = 1, outcome = 'aborted: the drop of the existing installation failed';
      raiserror('Drop of the existing installation failed: %s', 16, 1, @msg);
      set noexec on;
   end catch
end
end
go

/* ===== SECTION 3: TABLES ===== */
begin
exec (N'create schema SqlBLT authorization dbo;');
/* SqlBLT.config_partition: the partition functions of the SqlBLT tables, one row each. boundary_period is the period from one
   boundary of the function to the next (day, month or year), future_boundaries the number of boundaries kept ahead of now, so
   that the rows of those periods each find their partition and the last partition stays empty, and partitions_retained the
   number of partitions before the current one that keep their rows (0 = every partition is kept): older partitions are
   truncated. pfSqlBLT partitions SqlBLT.session_base (by now), pfSqlBLTSecond, pfSqlBLTMinute, pfSqlBLTHour and pfSqlBLTDay
   SqlBLT.agg_second, agg_minute, agg_hour and agg_day (by agg_time), pfSqlBLTMetric SqlBLT.metric_base (by now), and
   pfSqlBLTMetricMinute, pfSqlBLTMetricHour and pfSqlBLTMetricDay SqlBLT.metric_minute, metric_hour and metric_day (by agg_time).
   The functions are created from these rows, below; SqlBLT.MaintainPartitions reads them once a day, so a change takes effect at
   its next run (a change of boundary_period applies to the boundaries it adds from then on). */
create table SqlBLT.config_partition (
    function_name                  sysname          not null                -- the partition function
  , boundary_period                varchar(5)       not null                -- the period from one boundary to the next: day, month or year
  , future_boundaries              int              not null                -- the number of boundaries kept ahead of now
  , partitions_retained            int              not null                -- the number of partitions before the current one that keep their rows; 0 = every partition is kept
  , constraint pk_config_partition primary key clustered (function_name)
  , constraint ck_config_partition_function check (function_name in (N'pfSqlBLT', N'pfSqlBLTSecond', N'pfSqlBLTMinute', N'pfSqlBLTHour', N'pfSqlBLTDay', N'pfSqlBLTMetric', N'pfSqlBLTMetricMinute', N'pfSqlBLTMetricHour', N'pfSqlBLTMetricDay'))
  , constraint ck_config_partition_boundary_period check (boundary_period in ('day', 'month', 'year'))
  , constraint ck_config_partition_future_boundaries check (future_boundaries between 1 and 1000)
  , constraint ck_config_partition_partitions_retained check (partitions_retained between 0 and 13000)
);
insert SqlBLT.config_partition (function_name, boundary_period, future_boundaries, partitions_retained) values
  (N'pfSqlBLT',             'day', 30,  14)
, (N'pfSqlBLTSecond',       'day', 30,  14)
, (N'pfSqlBLTMinute',       'day', 30,  90)
, (N'pfSqlBLTHour',         'day', 30, 183)
, (N'pfSqlBLTDay',          'day', 30, 365)
, (N'pfSqlBLTMetric',       'day', 30,  14)
, (N'pfSqlBLTMetricMinute', 'day', 30,  90)
, (N'pfSqlBLTMetricHour',   'day', 30, 183)
, (N'pfSqlBLTMetricDay',    'day', 30, 365);
/* The partition functions and their schemes (ps in place of pf in the name), from SqlBLT.config_partition: RANGE RIGHT (a partition
   holds the rows from its boundary up to the next one), with a boundary for every period from the one of 7 days before the
   installation date to the last of the future boundaries, all on the database's default rows filegroup.
   SqlBLT.MaintainPartitions keeps them from then on: once a day it adds the future boundaries, truncates the partitions that are
   no longer retained and merges their boundaries away. */
declare @d date = convert(date, getdate()), @fn sysname, @period varchar(5), @future int, @b date, @edge date, @list nvarchar(max), @fg sysname, @ddl nvarchar(max), @n int;
select @fg = name from sys.filegroups where is_default = 1 and type = 'FG';                                           -- the rows filegroup; a memory-optimized filegroup is flagged default too
set @fn = N'';
while 1 = 1
begin
   select top (1) @fn = function_name, @period = boundary_period, @future = future_boundaries from SqlBLT.config_partition where function_name > @fn order by function_name;
   if @@rowcount = 0 break;
   set @b = dateadd(day, -7, @d);
   set @b = case @period when 'day' then @b when 'month' then datefromparts(year(@b), month(@b), 1) else datefromparts(year(@b), 1, 1) end;
   /* the last boundary: the start of the current period plus future_boundaries periods */
   set @edge = case @period when 'day' then dateadd(day, @future, @d) when 'month' then dateadd(month, @future, datefromparts(year(@d), month(@d), 1)) else datefromparts(year(@d) + @future, 1, 1) end;
   set @list = N'';
   while @b <= @edge
   begin
      set @list += case when @list = N'' then N'' else N', ' end + N'''' + convert(nvarchar(8), @b, 112) + N'''';
      set @b = case @period when 'day' then dateadd(day, 1, @b) when 'month' then dateadd(month, 1, @b) else dateadd(year, 1, @b) end;
   end
   set @ddl = N'create partition function ' + quotename(@fn) + N' (datetime) as range right for values (' + @list + N');'; exec (@ddl);
   set @ddl = N'create partition scheme ' + quotename(N'ps' + substring(@fn, 3, 128)) + N' as partition ' + quotename(@fn) + N' all to (' + quotename(@fg) + N');'; exec (@ddl);
   select @n = fanout from sys.partition_functions where name = @fn;
   print @fn + N': ' + convert(nvarchar(10), @n) + N' partitions, a boundary per ' + @period + N', the last one ' + convert(nvarchar(10), @edge, 120) + N', filegroup ' + @fg;
end
create table SqlBLT.ref_type (
    bpat_id                        smallint         not null
  , bpat_attribute                 nvarchar(128)    not null
  , constraint pk_ref_type primary key clustered (bpat_id)
);
insert SqlBLT.ref_type (bpat_id, bpat_attribute) values
  (1, 'req_status')
, (2, 'session_status')
, (3, 'command')
, (4, 'conn_db')
, (5, 'auth_db')
, (6, 'sqltext_objname')
, (7, 'wait_dbname')
, (8, 'wait_schname')
, (9, 'wait_objname')
, (10, 'wait_object_type')
, (11, 'wait_indexname')
, (12, 'wait_filename')
, (13, 'wait_filepath')
, (14, 'wait_resource')
, (15, 'last_wait_type')
, (16, 'wait_type')
, (17, 'task_wait_type')
, (18, 'req_mode')
, (19, 'tran_name')
, (20, 'resource_type')
, (21, 'resource_subtype')
, (22, 'resource_description')
, (23, 'host_name')
, (24, 'program_name')
, (25, 'client_interface_name')
, (26, 'login_name')
, (27, 'net_transport')
, (28, 'protocol_type')
, (29, 'encrypt_option')
, (30, 'auth_scheme')
, (31, 'client_net_address')
, (32, 'local_net_address')
, (33, 'error_message');
/* The row of the key -1 in SqlBLT.ref_value, SqlBLT.ref_sqltext, SqlBLT.ref_qplan and SqlBLT.ref_request, and the row of scope 0 in
   SqlBLT.metric_scope: an aggregate row holds -1 in the key of a dimension that its set lacks, and a metric of the instance has
   scope 0. That row is their parent, so that every such key can take a foreign key (SqlBLT.SetForeignKeys creates them). It
   holds the key and nothing else: its other columns are null, which a check allows in that row alone. */
create table SqlBLT.ref_value (
    bpat_value_id                  integer          not null identity(1,1)
  , bpat_id                        smallint         null                    -- null in the row of the key -1 alone
  , bpat_value_hash                binary(16)       null                    -- hashbytes('MD5', bpat_value)
  , bpat_value                     nvarchar(3072)   null
  , constraint pk_ref_value primary key clustered (bpat_value_id)
  , constraint ck_ref_value_none check (bpat_value_id = -1 or (bpat_id is not null and bpat_value_hash is not null and bpat_value is not null))
);
create unique nonclustered index ux_ref_value on SqlBLT.ref_value (bpat_id, bpat_value_hash);
set identity_insert SqlBLT.ref_value on; insert SqlBLT.ref_value (bpat_value_id) values (-1); set identity_insert SqlBLT.ref_value off;
create table SqlBLT.ref_sqltext (
    sqltextid                      integer          not null identity(1,1)
  , sqltext_chash                  varchar(88)      null                    -- hash of the template, or of the text as captured when @ParseSqlText = 0; null in the row of the key -1 alone
  , sqltext_parsed                 varbinary(max)       null                -- COMPRESS of the template (the text the SQL parser returns); null when @ParseSqlText = 0
  , sqltext_unparsed               varbinary(max)       null                -- COMPRESS of the text as captured: with @ParseSqlText = 1 the first original text that produced the template row; null when @StoreSqlTextSample = 0
  , sqltextleading                 nvarchar(2048)       null                -- first 2,048 characters of the template, or of the text as captured when @ParseSqlText = 0; null when neither is stored
  , constraint pk_ref_sqltext primary key clustered (sqltextid)
  , constraint ck_ref_sqltext_none check (sqltextid = -1 or sqltext_chash is not null)
);
create unique nonclustered index ux_ref_sqltext on SqlBLT.ref_sqltext (sqltext_chash);
set identity_insert SqlBLT.ref_sqltext on; insert SqlBLT.ref_sqltext (sqltextid) values (-1); set identity_insert SqlBLT.ref_sqltext off;
create table SqlBLT.ref_sqltext_key (
    sqltext_chash                  varchar(88)      not null                -- hash of the raw text as fetched
  , sqltextid                      integer          not null                -- ref_sqltext.sqltextid of its template
  , constraint pk_ref_sqltext_key primary key clustered (sqltext_chash)
);
create table SqlBLT.ref_qplan (
    qplanid                        integer          not null identity(1,1)
  , qplan_chash                    varchar(88)      null                    -- hash of the plan template, or of the plan as captured when @ParseQPlans = 0; null in the row of the key -1 alone
  , qplan_parsed                   varbinary(max)       null                -- COMPRESS of the template (the text the plan parser returns); null when @ParseQPlans = 0
  , qplan_unparsed                 varbinary(max)       null                -- COMPRESS of the plan as captured: with @ParseQPlans = 1 the first raw plan that produced the template row; null when @StoreQPlanSample = 0
  , constraint pk_ref_qplan primary key clustered (qplanid)
  , constraint ck_ref_qplan_none check (qplanid = -1 or qplan_chash is not null)
);
create unique nonclustered index ux_ref_qplan on SqlBLT.ref_qplan (qplan_chash);
set identity_insert SqlBLT.ref_qplan on; insert SqlBLT.ref_qplan (qplanid) values (-1); set identity_insert SqlBLT.ref_qplan off;
create table SqlBLT.ref_qplan_key (
    qplan_chash                    varchar(88)      not null                -- hash of the raw plan as fetched
  , qplanid                        integer          not null                -- ref_qplan.qplanid of its template
  , constraint pk_ref_qplan_key primary key clustered (qplan_chash)
);
create table SqlBLT.ref_qplan_hash (
    query_plan_hash                binary(8)        not null                -- the engine's query_plan_hash of a statement whose plan has been templated
  , qplanid                        integer          not null                -- ref_qplan.qplanid of the first template seen for it
  , constraint pk_ref_qplan_hash primary key clustered (query_plan_hash)
);
/* SqlBLT.ref_missing_index and SqlBLT.ref_query_missing_index: the missing index recommendations of SQL Server for the queries of
   the requests captured (SqlBLT.Collect, @CaptureMissingIndexes = 1). SqlBLT.ref_missing_index has one row per index recommended:
   its table and its three column lists, as SQL Server names them. SqlBLT.ref_query_missing_index has one row per statement text,
   query (query_hash, query_plan_hash) and index recommended for that query, with the first and the last poll at which the
   recommendation was found for a request captured; a row is written at most once a minute. Where the instance has
   sys.dm_db_missing_index_group_stats_query (SQL Server 2019 and later) the recommendations are read from that view at every
   poll, with its figures, and the index of a recommendation from sys.dm_db_missing_index_details when it is first found;
   where it has not, they are read from the MissingIndexes element of each plan a poll fetches, and last_seen follows the polls
   at which a request has the query. SqlBLT.MaintainPartitions deletes the rows of a statement text with the text, and then an
   index that no row names any more. */
create table SqlBLT.ref_missing_index (
    missing_index_id               integer          not null identity(1,1)
  , missing_index_hash             binary(16)       not null                -- hashbytes('MD5') of the table's three-part name and the three column lists: the row's natural key
  , dbname                         nvarchar(128)    null                    -- the table's database
  , schname                        nvarchar(128)    null                    -- its schema
  , objname                        nvarchar(128)    null                    -- the table
  , equality_columns               nvarchar(4000)   null                    -- the columns compared for equality, as sys.dm_db_missing_index_details lists them: [a], [b]
  , inequality_columns             nvarchar(4000)   null                    -- the columns of the other comparisons, listed likewise
  , included_columns               nvarchar(4000)   null                    -- the columns to include, listed likewise
  , constraint pk_ref_missing_index primary key clustered (missing_index_id)
);
create unique nonclustered index ux_ref_missing_index on SqlBLT.ref_missing_index (missing_index_hash);
create table SqlBLT.ref_query_missing_index (
    sqltextid                      integer          not null                -- ref_sqltext.sqltextid: the statement text of the requests
  , query_hash                     binary(8)        not null                -- the engine's query_hash of the requests
  , query_plan_hash                binary(8)        not null                -- the engine's query_plan_hash of the requests
  , missing_index_id               integer          not null                -- ref_missing_index.missing_index_id: the index recommended
  , first_seen                     datetime         not null                -- the first poll at which the recommendation was found for a request captured
  , last_seen                      datetime         not null                -- the last poll at which it was found; written at most once a minute
  , avg_user_impact                float            null                    -- percent: the view's avg_user_impact as last read; without the view the Impact of the plan's MissingIndexGroup
  , user_seeks                     bigint           null                    -- the view's user_seeks as last read; null without the view
  , user_scans                     bigint           null                    -- the view's user_scans as last read; null without the view
  , avg_total_user_cost            float            null                    -- the view's avg_total_user_cost as last read; null without the view
  , group_handle                   integer          null                    -- the view's group_handle of the recommendation: it identifies the recommendation while the instance runs, so a row seen since the instance started is found again by it; null without the view
  , constraint pk_ref_query_missing_index primary key clustered (sqltextid, query_hash, query_plan_hash, missing_index_id)
);
create nonclustered index ix_ref_query_missing_index on SqlBLT.ref_query_missing_index (missing_index_id);
/* The attributes of the query plans (SqlBLT.Collect, @QPlanLogAttributes = 1): what a plan carries besides its shape, read from
   the text of each plan a poll fetches. A plan template (SqlBLT.ref_qplan) holds the shape alone, so that one plan has one row
   there whatever its attributes.
   SqlBLT.ref_qplan_time has one row per plan and set of the values that differ from one compilation to the next: CompileTime,
   CompileCPU, CompileMemory and the SerialDesiredMemory of the memory grant. A row of SqlBLT.session_base names it (qplan_time_id).
   SqlBLT.ref_qplan_attribute has one row per plan and combination of the other attributes: UsePlan, the plan guide,
   NonParallelPlanReason, CardinalityEstimationModelVersion, StatementOptmEarlyAbortReason, the number of joins without a join
   predicate (the warning NoJoinPredicate), and three lists. A row of SqlBLT.session_base names it (qplan_att_id).
   The lists are the warnings of the query optimizer that name objects, each object stored once:
     SqlBLT.ref_qplan_att_no_statistics  the columns without statistics (ColumnsWithNoStatistics)     -> SqlBLT.ref_qplan_column
     SqlBLT.ref_qplan_att_convert        the conversions that affect the plan (PlanAffectingConvert)  -> SqlBLT.ref_qplan_convert
     SqlBLT.ref_qplan_att_unmatched_index  the filtered indexes that the statement, being parameterised, cannot use
                                         (UnmatchedIndexes)                                           -> SqlBLT.ref_qplan_index
   A conversion names the column it converts (SqlBLT.ref_qplan_column), so that a column is one row whichever warning names it.
   SqlBLT.ref_query_qplan_attribute says which statement text had which combination, with the first and the last poll at which a
   request captured had it; a row is written at most once a minute.
   The names are stored as SQL Server gives them. A text value that repeats (the name of a database, a schema, a table or a plan
   guide, a reason, a conversion issue, a data type) is stored once, in SqlBLT.ref_qplan_value; the other tables hold its
   qplan_value_id. SqlBLT.MaintainPartitions deletes the rows of a plan with the plan. */
create table SqlBLT.ref_qplan_value (
    qplan_value_id                 integer          not null identity(1,1)
  , qplan_value                    nvarchar(128)    not null                -- the text, as SQL Server gives it
  , constraint pk_ref_qplan_value primary key clustered (qplan_value_id)
);
create unique nonclustered index ux_ref_qplan_value on SqlBLT.ref_qplan_value (qplan_value);
create table SqlBLT.ref_qplan_attribute (
    qplan_att_id                   integer          not null identity(1,1)
  , qplanid                        integer          not null                -- ref_qplan.qplanid: the plan
  , att_hash                       binary(16)       not null                -- hashbytes('MD5') of the columns below and of the ids of the three lists: finds a combination again; it holds no data of its own
  , use_plan                       bit              null                    -- UsePlan: 1 = the plan is forced (a USE PLAN hint, a plan guide or Query Store)
  , ce_model_version               smallint         null                    -- CardinalityEstimationModelVersion: 70 = the legacy cardinality estimator
  , no_join_predicates             smallint         not null                -- the joins of the plan without a join predicate (the warning NoJoinPredicate)
  , plan_guide_db_id               integer          null                    -- ref_qplan_value.qplan_value_id: PlanGuideDB, the database of the plan guide applied
  , plan_guide_name_id             integer          null                    -- ref_qplan_value.qplan_value_id: PlanGuideName, the plan guide applied
  , non_parallel_plan_reason_id    integer          null                    -- ref_qplan_value.qplan_value_id: NonParallelPlanReason, why the plan is serial, as SQL Server states it
  , optm_early_abort_reason_id     integer          null                    -- ref_qplan_value.qplan_value_id: StatementOptmEarlyAbortReason: TimeOut, MemoryLimitExceeded or GoodEnoughPlanFound
  , constraint pk_ref_qplan_attribute primary key clustered (qplan_att_id)
);
create unique nonclustered index ux_ref_qplan_attribute on SqlBLT.ref_qplan_attribute (qplanid, att_hash);
create table SqlBLT.ref_qplan_time (
    qplan_time_id                  integer          not null identity(1,1)
  , qplanid                        integer          not null                -- ref_qplan.qplanid: the plan
  , compile_ms                     integer          null                    -- CompileTime: milliseconds
  , compile_cpu_ms                 integer          null                    -- CompileCPU: milliseconds
  , compile_memory_kb              integer          null                    -- CompileMemory: KB
  , serial_desired_memory_kb       bigint           null                    -- SerialDesiredMemory of the memory grant: KB
  , last_seen                      datetime         not null                -- the last poll at which a request captured had these values; written at most once a minute
  , constraint pk_ref_qplan_time primary key clustered (qplan_time_id)
);
create unique nonclustered index ux_ref_qplan_time on SqlBLT.ref_qplan_time (qplanid, compile_ms, compile_cpu_ms, compile_memory_kb, serial_desired_memory_kb);
create table SqlBLT.ref_qplan_column (
    qplan_column_id                integer          not null identity(1,1)
  , colname                        nvarchar(128)    not null                -- the column
  , dbname_id                      integer          null                    -- ref_qplan_value.qplan_value_id: the column's database; null where the plan names none
  , schname_id                     integer          null                    -- ref_qplan_value.qplan_value_id: its schema
  , objname_id                     integer          null                    -- ref_qplan_value.qplan_value_id: its table or view
  , constraint pk_ref_qplan_column primary key clustered (qplan_column_id)
);
create unique nonclustered index ux_ref_qplan_column on SqlBLT.ref_qplan_column (dbname_id, schname_id, objname_id, colname);
create table SqlBLT.ref_qplan_index (
    qplan_index_id                 integer          not null identity(1,1)
  , indexname                      nvarchar(128)    not null                -- the index
  , dbname_id                      integer          null                    -- ref_qplan_value.qplan_value_id: the index's database
  , schname_id                     integer          null                    -- ref_qplan_value.qplan_value_id: its schema
  , objname_id                     integer          null                    -- ref_qplan_value.qplan_value_id: its table or view
  , constraint pk_ref_qplan_index primary key clustered (qplan_index_id)
);
create unique nonclustered index ux_ref_qplan_index on SqlBLT.ref_qplan_index (dbname_id, schname_id, objname_id, indexname);
create table SqlBLT.ref_qplan_convert (
    qplan_convert_id               integer          not null identity(1,1)
  , qplan_column_id                integer          null                    -- ref_qplan_column.qplan_column_id: the column converted; null where the expression converts no column
  , expression                     nvarchar(400)    not null                -- Expression: the conversion as SQL Server states it, its literals masked by the SQL parser; the first 400 characters
  , convert_issue_id               integer          not null                -- ref_qplan_value.qplan_value_id: ConvertIssue: Seek Plan (the conversion prevented an index seek) or Cardinality Estimate
  , to_type_id                     integer          null                    -- ref_qplan_value.qplan_value_id: the data type converted to
  , constraint pk_ref_qplan_convert primary key clustered (qplan_convert_id)
);
create unique nonclustered index ux_ref_qplan_convert on SqlBLT.ref_qplan_convert (convert_issue_id, qplan_column_id, to_type_id, expression);
create table SqlBLT.ref_qplan_att_no_statistics (
    qplan_att_id                   integer          not null                -- ref_qplan_attribute.qplan_att_id
  , qplan_column_id                integer          not null                -- ref_qplan_column.qplan_column_id: a column without statistics
  , constraint pk_ref_qplan_att_no_statistics primary key clustered (qplan_att_id, qplan_column_id)
);
create nonclustered index ix_ref_qplan_att_no_statistics on SqlBLT.ref_qplan_att_no_statistics (qplan_column_id);
create table SqlBLT.ref_qplan_att_convert (
    qplan_att_id                   integer          not null                -- ref_qplan_attribute.qplan_att_id
  , qplan_convert_id               integer          not null                -- ref_qplan_convert.qplan_convert_id: a conversion that affects the plan
  , constraint pk_ref_qplan_att_convert primary key clustered (qplan_att_id, qplan_convert_id)
);
create nonclustered index ix_ref_qplan_att_convert on SqlBLT.ref_qplan_att_convert (qplan_convert_id);
create table SqlBLT.ref_qplan_att_unmatched_index (
    qplan_att_id                   integer          not null                -- ref_qplan_attribute.qplan_att_id
  , qplan_index_id                 integer          not null                -- ref_qplan_index.qplan_index_id: a filtered index the statement cannot use
  , constraint pk_ref_qplan_att_unmatched_index primary key clustered (qplan_att_id, qplan_index_id)
);
create nonclustered index ix_ref_qplan_att_unmatched_index on SqlBLT.ref_qplan_att_unmatched_index (qplan_index_id);
create table SqlBLT.ref_query_qplan_attribute (
    sqltextid                      integer          not null                -- ref_sqltext.sqltextid: the statement text of the requests
  , qplan_att_id                   integer          not null                -- ref_qplan_attribute.qplan_att_id: the combination their plan had
  , first_seen                     datetime         not null                -- the first poll at which a request captured had the text with the combination
  , last_seen                      datetime         not null                -- the last poll at which one had; written at most once a minute
  , constraint pk_ref_query_qplan_attribute primary key clustered (sqltextid, qplan_att_id)
);
create nonclustered index ix_ref_query_qplan_attribute on SqlBLT.ref_query_qplan_attribute (qplan_att_id);
/* SqlBLT.ref_counts: the reference counts of the statement texts, the query plans and the dictionary values. A row says how many
   references the rows of one table (objid) hold to one row of SqlBLT.ref_sqltext, SqlBLT.ref_qplan or SqlBLT.ref_value
   (ref_objid, ref_id). The tables counted are SqlBLT.session_base, agg_second, agg_minute, agg_hour and agg_day; the key -1 of
   an aggregate row whose set lacks the dimension is not a reference. objid and ref_objid are SqlBLT.size_object.objid, so the
   rows of a text, plan or value show where its references are: in the rows as captured and at each grain of the aggregates.
   A count is added in the transaction that inserts the rows (SqlBLT.load_sessions for SqlBLT.session_base, SqlBLT.Aggregate for
   the aggregate tables) and taken off by SqlBLT.MaintainPartitions when it truncates a partition; a count that reaches 0 loses
   its row. A text or plan without a row here is referenced by no row: SqlBLT.MaintainPartitions deletes it. The key leads
   with objid, so the capture and the aggregation write different rows on different pages, and the locks of the table are not
   escalated to a table lock: neither waits for the other. SqlBLT.MaintainPartitions rebuilds the counts from the rows on the
   days that its settings RebuildRefCountsDayOfMonth and RebuildRefCountsDayOfWeek name. */
create table SqlBLT.ref_counts (
    objid                          smallint         not null                -- size_object.objid: the table that holds the references
  , ref_objid                      smallint         not null                -- size_object.objid: the table referenced: ref_sqltext, ref_qplan or ref_value
  , ref_id                         integer          not null                -- the row referenced: its sqltextid, qplanid or bpat_value_id
  , ref_count                      bigint           not null                -- the number of references
  , constraint pk_ref_counts primary key clustered (objid, ref_objid, ref_id)
);
alter table SqlBLT.ref_counts set (lock_escalation = disable);
create table SqlBLT.session_base (
    [now]                          datetime         not null                -- time of the poll; leading key and partitioning column
  , row_id                         integer          not null                -- the script's #session.id (view column id); joins the log tables
  , BLT                            char(1)          null
  , session_id                     smallint         null
  , blocked                        smallint         null
  , topblock                       int              null
  , req_status_id                  integer          null                   -- bpat_id 1
  , session_status_id              integer          null                   -- bpat_id 2
  , open_trans                     int              null
  , elapsed_ms                     bigint           null
  , wait_time_ms                   bigint           null
  , req_cpu_ms                     bigint           null
  , req_logical_reads              bigint           null
  , req_phys_reads                 bigint           null
  , req_writes                     bigint           null
  , mem_used                       bigint           null
  , command_id                     integer          null                   -- bpat_id 3
  , conn_dbid                      int              null
  , conn_db_id                     integer          null                   -- bpat_id 4
  , auth_dbid                      int              null
  , auth_db_id                     integer          null                   -- bpat_id 5
  , sqltext_source                 char(1)          null
  , sqltext_objname_id             integer          null                   -- bpat_id 6
  , wait_dbid                      bigint           null
  , wait_dbname_id                 integer          null                   -- bpat_id 7
  , wait_schname_id                integer          null                   -- bpat_id 8
  , wait_objname_id                integer          null                   -- bpat_id 9
  , wait_object_type_id            integer          null                   -- bpat_id 10
  , wait_index_id                  int              null
  , wait_indexname_id              integer          null                   -- bpat_id 11
  , wait_partition_number          int              null
  , wait_filename_id               integer          null                   -- bpat_id 12
  , wait_filepath_id               integer          null                   -- bpat_id 13
  , wait_object_id                 bigint           null
  , wait_file_id                   bigint           null
  , wait_resource_id               integer          null                   -- bpat_id 14
  , last_wait_type_id              integer          null                   -- bpat_id 15
  , connect_time                   datetime         null
  , last_req_end_time              datetime         null
  , last_req_start_time            datetime         null
  , wait_type_id                   integer          null                   -- bpat_id 16
  , task_wait_type_id              integer          null                   -- bpat_id 17
  , task_wait_ms                   bigint           null
  , is_user                        bit              not null default 0
  , req_mode_id                    integer          null                   -- bpat_id 18
  , tran_begin_time                datetime         null
  , ms_since_tran_begin_time       bigint           null
  , tran_name_id                   integer          null                   -- bpat_id 19
  , is_implicit_tran               smallint         null
  , resource_type_id               integer          null                   -- bpat_id 20
  , resource_subtype_id            integer          null                   -- bpat_id 21
  , resource_descr_id              integer          null                   -- bpat_id 22
  , resource_associated_entity_id  bigint           null
  , resource_lock_partition        int              null
  , statement_start_offset         int              null
  , statement_end_offset           int              null
  , query_hash                     binary(8)        null
  , query_plan_hash                binary(8)        null
  , host_name_id                   integer          null                   -- bpat_id 23
  , program_name_id                integer          null                   -- bpat_id 24
  , host_process_id                int              null
  , client_version                 bigint           null
  , client_interface_id            integer          null                   -- bpat_id 25
  , login_name_id                  integer          null                   -- bpat_id 26
  , tran_isolation_level           smallint         null
  , lock_timeout                   int              null
  , deadlock_priority              int              null
  , net_transport_id               integer          null                   -- bpat_id 27
  , protocol_type_id               integer          null                   -- bpat_id 28
  , protocol_version               int              null
  , encrypt_option_id              integer          null                   -- bpat_id 29
  , auth_scheme_id                 integer          null                   -- bpat_id 30
  , node_affinity                  smallint         null
  , conn_packet_reads              bigint           null
  , conn_packet_writes             bigint           null
  , conn_last_read                 datetime         null
  , conn_last_write                datetime         null
  , net_packet_size                int              null
  , client_net_addr_id             integer          null                   -- bpat_id 31
  , client_tcp_port                int              null
  , local_net_addr_id              integer          null                   -- bpat_id 32
  , local_tcp_port                 int              null
  , sql_handle                     varbinary(64)    null
  , secs_since_last_req_end        bigint           null
  , isdbccpage                     smallint         null
  , waittype                       binary(2)        null
  , qplan_key                      char(18)         null
  , plan_handle                    varbinary(64)    null
  , percent_complete               decimal(5,2)     null
  , est_completion_time            bigint           null
  , pass                           char(2)          null
  , error_number                   int              null
  , error_message_id               integer          null                   -- bpat_id 33
  , sqltextid                      integer          null                   -- ref_sqltext.sqltextid
  , qplanid                        integer          null                   -- ref_qplan.qplanid
  , req_wait_ms_inc                bigint           null                   -- the request's work in the poll's window (SqlBLT.Collect): its wait
  , req_cpu_ms_inc                 bigint           null                   -- growth of req_cpu_ms
  , req_logical_reads_inc          bigint           null                   -- growth of req_logical_reads
  , req_phys_reads_inc             bigint           null                   -- growth of req_phys_reads
  , req_writes_inc                 bigint           null                   -- growth of req_writes
  , stmt_wait_ms_inc               bigint           null                   -- the statement's (sql_handle and offsets) work in the window: its wait
  , stmt_cpu_ms_inc                bigint           null                   -- the request's, null on the statement's first sample
  , stmt_logical_reads_inc         bigint           null                   -- the request's, null on the statement's first sample
  , stmt_phys_reads_inc            bigint           null                   -- the request's, null on the statement's first sample
  , stmt_writes_inc                bigint           null                   -- the request's, null on the statement's first sample
  , child_wait_ms                  bigint           null                   -- the blocking hierarchy under the session at the poll (B and T rows, null for L): the sum of wait_time_ms of the requests it blocks, directly or through other blocked requests; 0 when it blocks none
  , child_wait_ms_inc              bigint           null                   -- the same over req_wait_ms_inc: those requests' wait in the poll's window
  , qplan_att_id                   integer          null                   -- ref_qplan_attribute.qplan_att_id: the attributes of the plan at the poll; null with @QPlanLogAttributes = 0
  , qplan_time_id                  integer          null                   -- ref_qplan_time.qplan_time_id: the compile values of the plan at the poll; null with @QPlanLogAttributes = 0
  , constraint pk_session_base primary key clustered ([now], row_id) with (data_compression = page) on psSqlBLT ([now])
);
create table SqlBLT.log_capture (
    [now]                          datetime         not null
  , version                        char(13)         not null
  , rows_returned                  integer          not null
  , duration_ms                    integer          not null
  , ms_classify                    integer          null                    -- classification read (B, T, L rows)
  , ms_detail                      integer          null                    -- detail read of sessions, requests, connections
  , ms_resolve                     integer          null                    -- resource parsing and catalog resolution
  , ms_cache                       integer          null                    -- text and plan fetches
  , ms_capture                     integer          null                    -- increments, insert into the capture view (trigger: dictionary values, key mapping, session_base rows), request state; without ms_missing_index and ms_qplan_attribute
  , cycles                         integer          null                    -- B rows that reach no head blocker (a blocking cycle), not reported as B rows
  , ms_text_fetch                  integer          null                    -- text fetch and raw hashing (part of ms_cache)
  , ms_plan_fetch                  integer          null                    -- plan fetch and raw hashing (part of ms_cache)
  , plans_fetched                  integer          null                    -- distinct (plan_handle, offsets) keys fetched
  , plans_skipped                  integer          null                    -- distinct keys not parsed or stored again: their query_plan_hash already has a template (@QPlanSkipStorageOfKnownHashes = 1); with @QPlanLogAttributes = 1 they are fetched all the same
  , texts_parsed                   integer          null                    -- texts passed through the SQL parser (raw hashes not seen before)
  , text_chars_parsed              integer          null                    -- their characters
  , ms_text_parse                  integer          null                    -- their templating time
  , plans_parsed                   integer          null                    -- plans passed through the plan parser (raw hashes not seen before)
  , plan_chars_parsed              integer          null                    -- their characters
  , plan_chars_max                 integer          null                    -- the largest of them
  , ms_plan_parse                  integer          null                    -- their templating time, one plan at a time
  , ms_plan_parse_max              integer          null                    -- the slowest of them
  , ms_store                       integer          null                    -- template hashing, compression and the ref_sqltext, ref_qplan, key and hash inserts
  , window_ms                      integer          null                    -- the poll's window: milliseconds since the previous poll, at most @MaxPollGapSeconds
  , ms_missing_index               integer          null                    -- the missing index recommendations: their read (the view, or the plans fetched) and their store; null with @CaptureMissingIndexes = 0
  , missing_indexes                integer          null                    -- the recommendations of the queries of the poll: the rows the view holds for them, or without the view the rows stored for them; null with @CaptureMissingIndexes = 0
  , ms_qplan_attribute             integer          null                    -- the attributes of the query plans: their read from the plans fetched and their store; null with @QPlanLogAttributes = 0
  , constraint pk_log_capture primary key clustered ([now])
);
create table SqlBLT.log_capture_error (
    [now]                          datetime         not null
  , id                             integer          not null
  , pass                           char(2)          not null
  , dbid                           integer              null
  , error_number                   integer              null
  , error_message                  nvarchar(2048)       null
  , session_row_id                 integer              null
  , session_id                     integer              null
  , BLT                            char(1)              null
  , constraint pk_log_capture_error primary key clustered ([now], id)
);
create table SqlBLT.request_state (
    session_id                     smallint         not null                -- with last_req_start: the request key
  , last_req_start                 datetime         not null
  , req_cpu_ms                     bigint           not null                -- the request's last known sample (SqlBLT.Collect), for the next poll's increments
  , req_logical_reads              bigint           not null
  , req_phys_reads                 bigint           not null
  , req_writes                     bigint           not null
  , wait_time_ms                   bigint           not null
  , wait_type                      nvarchar(256)    null
  , sql_handle                     varbinary(64)    null                    -- with the offsets: the statement of the sample
  , stmt_start_offset              int              null
  , stmt_end_offset                int              null
  , last_now                       datetime         not null                -- the poll of the sample; rows a day older than a poll go, at the first poll of each hour
  , constraint pk_request_state primary key clustered (session_id, last_req_start)
);
create table SqlBLT.log_maintenance (
    maint_id                       integer          not null identity(1,1)
  , started                        datetime         not null                -- start of the execution; the daily gate of SqlBLT.MaintainPartitions reads it
  , ended                          datetime         null                    -- null while the execution runs, and when it ended without recording its outcome
  , version                        char(13)         not null
  , outcome                        varchar(10)      not null default ''     -- started, completed, failed
  , error_message                  nvarchar(2048)   null                    -- of a failed execution
  , ms_total                       int              null                    -- milliseconds from started to ended
  , boundaries_split               int              null                    -- boundaries added: each one a new partition
  , partitions_truncated           int              null
  , boundaries_merged              int              null                    -- boundaries removed: each one an empty partition joined to its neighbour
  , rows_truncated                 bigint           null
  , sqltext_deleted                int              null                    -- ref_sqltext rows deleted, each with its ref_sqltext_key rows
  , qplans_deleted                 int              null                    -- ref_qplan rows deleted, each with its ref_qplan_key and ref_qplan_hash rows
  , ref_rebuild_ms                 int              null                    -- the reference counts were rebuilt from the rows: its time; null = no rebuild
  , ref_counts_corrected           int              null                    -- by that rebuild: the counts that differed from the rows; null = no rebuild
  , constraint pk_log_maintenance primary key clustered (maint_id)
);
create table SqlBLT.log_maintenance_partition (
    maint_id                       integer          not null                -- log_maintenance.maint_id
  , part_id                        integer          not null                -- 1, 2, 3 ... within the execution, in the order of the work
  , function_name                  sysname          not null                -- the partition function
  , table_name                     sysname          null                    -- the table truncated; for a split or a merge the table of the function, null when the function has several
  , range_from                     datetime         null                    -- the partition: from this boundary, which a split added and a merge removed; null for the first partition
  , range_to                       datetime         null                    -- up to, excluding, this one; null for the last partition
  , split_ms                       int              null                    -- the partition was created by a split: its time; null = no split
  , truncate_ms                    int              null                    -- the partition was truncated: its time, with the count of its references and their removal from SqlBLT.ref_counts; null = no truncation
  , rows_truncated                 bigint           null
  , sqltext_deleted                int              null                    -- not used: the texts are deleted after the retention, and SqlBLT.log_maintenance counts them
  , qplans_deleted                 int              null                    -- not used: the plans are deleted after the retention, and SqlBLT.log_maintenance counts them
  , merge_ms                       int              null                    -- the boundary at range_from was merged away: its time; null = no merge
  , constraint pk_log_maintenance_partition primary key clustered (maint_id, part_id)
);
/* The size log: SqlBLT.MaintainPartitions records once a day how large the SqlBLT tables are, so that the growth of the database
   and of each kind of data in it can be followed over time. SqlBLT.size_type names the data types: the statement texts
   (sqltext), the query plans (qplantext), and the BLT data and the metrics, each at its grains (base = the rows as captured,
   then the aggregates by second, minute, hour and day), so that the rows of one typename sum to its total. SqlBLT.size_object
   names the tables and gives each its data type, so that a logged size carries objid and never a name; a table that holds none
   of these kinds of data (a dictionary, a log, configuration, state) has no type. SqlBLT.size_table gets one row per table at
   every execution, and SqlBLT.size_partition one row per time partition of a partitioned table that holds rows: the size of
   the data retained for that period. maint_id is the execution: SqlBLT.log_maintenance has its time. The sizes are in KB and
   counted as sp_spaceused counts them, so that reserved_kb = data_kb + index_kb + unused_kb; a memory-optimized table has no
   pages and is not logged. The size tables keep their rows. */
create table SqlBLT.size_type (
    typeid                         smallint         not null
  , typename                       varchar(20)      not null                -- the kind of data: sqltext, qplantext, blt or metric
  , grain                          varchar(10)      null                    -- of blt and metric: base (the rows as captured), second, minute, hour or day
  , constraint pk_size_type primary key clustered (typeid)
);
insert SqlBLT.size_type (typeid, typename, grain) values
  (1,  'sqltext',   null)
, (2,  'qplantext', null)
, (3,  'blt',       'base')
, (4,  'blt',       'second')
, (5,  'blt',       'minute')
, (6,  'blt',       'hour')
, (7,  'blt',       'day')
, (8,  'metric',    'base')
, (9,  'metric',    'minute')
, (10, 'metric',    'hour')
, (11, 'metric',    'day');
create table SqlBLT.size_object (
    objid                          smallint         not null
  , objname                        sysname          not null                -- the table, without the schema
  , typeid                         smallint         null                    -- size_type.typeid: the table's data type; null = none
  , constraint pk_size_object primary key clustered (objid)
);
create unique nonclustered index ux_size_object on SqlBLT.size_object (objname);
insert SqlBLT.size_object (objid, objname, typeid) values
  (1,  N'ref_sqltext',                1)
, (2,  N'ref_sqltext_key',            1)
, (3,  N'ref_qplan',                  2)
, (4,  N'ref_qplan_key',              2)
, (5,  N'ref_qplan_hash',             2)
, (6,  N'session_base',               3)
, (7,  N'agg_second',                 4)
, (8,  N'agg_minute',                 5)
, (9,  N'agg_hour',                   6)
, (10, N'agg_day',                    7)
, (11, N'metric_base',                8)
, (12, N'metric_minute',              9)
, (13, N'metric_hour',                10)
, (14, N'metric_day',                 11)
, (15, N'ref_type',                   null)
, (16, N'ref_value',                  null)
, (17, N'ref_request',                null)
, (18, N'request_state',              null)
, (19, N'log_capture',                null)
, (20, N'log_capture_error',          null)
, (21, N'log_aggregate',              null)
, (22, N'log_metrics',                null)
, (23, N'log_metrics_aggregate',      null)
, (24, N'log_metrics_error',          null)
, (25, N'log_maintenance',            null)
, (26, N'log_maintenance_partition',  null)
, (27, N'config_partition',           null)
, (28, N'config_setting',             null)
, (29, N'config_version',             null)
, (30, N'agg_dimension',              null)
, (31, N'agg_set',                    null)
, (32, N'metric',                     null)
, (33, N'metric_wait_skip',           null)
, (34, N'metric_state',               null)
, (35, N'metric_scope',               null)
, (36, N'size_type',                  null)
, (37, N'size_object',                null)
, (38, N'size_table',                 null)
, (39, N'size_partition',             null)
, (40, N'ref_counts',                 null)
, (41, N'ref_missing_index',          null)
, (42, N'ref_query_missing_index',    null)
, (43, N'ref_qplan_attribute',        null)
, (44, N'ref_qplan_time',             null)
, (45, N'ref_qplan_column',           null)
, (46, N'ref_qplan_index',            null)
, (47, N'ref_qplan_convert',          null)
, (48, N'ref_qplan_att_no_statistics', null)
, (49, N'ref_qplan_att_convert',      null)
, (50, N'ref_qplan_att_unmatched_index', null)
, (51, N'ref_query_qplan_attribute',  null)
, (52, N'ref_qplan_value',            null);
create table SqlBLT.size_table (
    maint_id                       integer          not null                -- log_maintenance.maint_id: the execution that logged the size
  , objid                          smallint         not null                -- size_object.objid
  , rows                           bigint           not null
  , reserved_kb                    bigint           not null                -- the space allocated to the table and its indexes
  , data_kb                        bigint           not null                -- of it: the rows, with their large values
  , index_kb                       bigint           not null                -- the indexes
  , unused_kb                      bigint           not null                -- allocated and not used yet
  , constraint pk_size_table primary key clustered (maint_id, objid) with (data_compression = page)
);
create table SqlBLT.size_partition (
    maint_id                       integer          not null                -- log_maintenance.maint_id: the execution that logged the size
  , objid                          smallint         not null                -- size_object.objid
  , part_id                        smallint         not null                -- 1, 2, 3 ... within the table: its partitions that hold rows, the oldest first
  , range_from                     datetime         null                    -- the partition: from this boundary; null for the first partition
  , range_to                       datetime         null                    -- up to, excluding, this one; null for the last partition
  , rows                           bigint           not null
  , reserved_kb                    bigint           not null                -- the space allocated to the partition
  , data_kb                        bigint           not null                -- of it: the rows, with their large values
  , index_kb                       bigint           not null                -- the indexes
  , unused_kb                      bigint           not null                -- allocated and not used yet
  , constraint pk_size_partition primary key clustered (maint_id, objid, part_id) with (data_compression = page)
);
/* SqlBLT.config_setting: the settings of SqlBLT.Collect, SqlBLT.CollectMetrics, SqlBLT.Aggregate, SqlBLT.AggregateMetrics and
   SqlBLT.MaintainPartitions, one row per parameter of the procedure. A parameter that an execution does not pass takes the value
   of its row here, read at the start of every execution, so that a change applies from the next one; the job steps pass none. A
   parameter that is passed applies to that execution alone. value is kept between min_value and max_value. */
create table SqlBLT.config_setting (
    procedure_name                 sysname          not null                -- Collect, CollectMetrics, Aggregate, AggregateMetrics or MaintainPartitions
  , setting_name                   sysname          not null                -- the procedure's parameter of this name, without the @
  , value                          bigint           not null                -- what the procedure runs with when the parameter is not passed
  , min_value                      bigint           not null                -- the lowest and
  , max_value                      bigint           not null                -- the highest value the setting takes
  , description                    nvarchar(400)    not null
  , constraint pk_config_setting primary key clustered (procedure_name, setting_name)
  , constraint ck_config_setting_value check (value between min_value and max_value)
);
insert SqlBLT.config_setting (procedure_name, setting_name, value, min_value, max_value, description) values
  (N'Collect',            N'WaitTimeFilterMS',             10, 0, 2147483647, N'a blocking hierarchy is kept, with all its sessions, when one of its B rows has waited longer than this; L = user requests older than this')
, (N'Collect',            N'PageIOLatchLookupBudgetMS',  5000, 0, 2147483647, N'per run: page lookups of PAGEIOLATCH rows beyond this are skipped (pass p2); 0 = none')
, (N'Collect',            N'MaxSleepingBatchChars',      8000, 0, 2147483647, N'text kept for a sleeping T row, whose only text is its whole most recent batch')
, (N'Collect',            N'KeepDatabaseNames',             1, 0,          1, N'text and plan templates: 1 = database names stay, 0 = each database name becomes ? (system databases stay)')
, (N'Collect',            N'KeepSchemaNames',               1, 0,          1, N'text and plan templates: 1 = schema names stay, 0 = each schema name becomes ? (dbo, sys and INFORMATION_SCHEMA stay)')
, (N'Collect',            N'KeepObjectNames',               1, 0,          1, N'text and plan templates: 1 = object names stay, 0 = each table, view, function, procedure and index name becomes ? (sys objects and sp_/xp_ names stay)')
, (N'Collect',            N'ParseSqlText',                  1, 0,          1, N'statement texts: 1 = each text is de-parameterised and stored as its template, 0 = the SQL parser is not run and each distinct text as captured is a statement of its own')
, (N'Collect',            N'StoreSqlTextSample',            1, 0,          1, N'statement texts: 1 = the text as captured is stored (with ParseSqlText = 1: the first original text of each template, as a sample), 0 = it is not stored')
, (N'Collect',            N'QPlanStatementText',            2, 0,          2, N'plan template: 0 = remove the statement text, 1 = keep the original statement text, 2 = keep the parsed statement text')
, (N'Collect',            N'QPlanKeepMissingIndexes',       0, 0,          1, N'plan template: 0 = MissingIndexes removed, 1 = kept with Impact set to 0')
, (N'Collect',            N'ParseQPlans',                   1, 0,          1, N'query plans: 1 = each plan is de-parameterised and stored as its template, 0 = the plan parser is not run and each distinct plan fetched is a plan of its own (with QPlanSkipStorageOfKnownHashes = 1 a plan is not stored when its query_plan_hash already has one)')
, (N'Collect',            N'StoreQPlanSample',              1, 0,          1, N'query plans: 1 = the plan as captured is stored (with ParseQPlans = 1: the first original plan of each template, as a sample), 0 = it is not stored')
, (N'Collect',            N'QPlanSkipStorageOfKnownHashes', 1, 0,          1, N'plan storage: 1 = a statement whose query_plan_hash already has a template is not parsed or stored again and its rows map to that template, 0 = every distinct plan fetched is stored, keyed by its raw hash')
, (N'Collect',            N'MaxPollGapSeconds',            60, 1, 2147483647, N'increments: a poll''s window is the time since the previous poll, at most this many seconds; a row''s increments are its request''s and statement''s work in the window')
, (N'Collect',            N'CaptureMissingIndexes',         1, 0,          1, N'missing index recommendations of SQL Server for the queries of the requests captured: 1 = they are stored (SQL Server 2019 and later: read from sys.dm_db_missing_index_group_stats_query at every poll; before it: read from each plan a poll fetches), 0 = they are not read')
, (N'Collect',            N'QPlanLogAttributes',            1, 0,          1, N'attributes of the query plans (warnings of the query optimizer, forced plan, plan guide, compile time and memory): 1 = the plan of every request captured is fetched at every poll and its attributes are logged, 0 = they are not logged and a plan is fetched only to be stored')
, (N'CollectMetrics',     N'MaxIntervalSeconds',         3600, 1, 2147483647, N'a previous run older than this gives no deltas: the state is rebuilt')
, (N'CollectMetrics',     N'SkipIdleDatabaseIO',            1, 0,          1, N'1 = a per-database file IO row with no activity in the interval (a zero delta) is not stored; the aggregates'' rates divide by the bucket''s seconds, so a missing row counts as zero')
, (N'Aggregate',          N'MaxPollsPerBatch',             30, 1, 2147483647, N'polls per batch')
, (N'Aggregate',          N'MaxBatches',                   20, 1, 2147483647, N'batches per execution')
, (N'Aggregate',          N'StatementFirstSampleNull',      0, 0,          1, N'statement sums: 1 = the first sample of a statement adds nothing to stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads and stmt_writes, 0 = it adds its request increments')
, (N'AggregateMetrics',   N'MaxPollsPerBatch',            120, 1, 2147483647, N'runs per batch')
, (N'AggregateMetrics',   N'MaxBatches',                   50, 1, 2147483647, N'batches per execution')
, (N'AggregateMetrics',   N'InMemoryWorkTables',            0, 0,          1, N'where a batch is staged: 1 = the memory-optimized tables SqlBLT.metric_agg_polls and SqlBLT.metric_agg_rows, created when missing; 0 = temporary tables')
, (N'MaintainPartitions', N'DailyCleanupAfterHour',         1, 0,         23, N'0 to 23: the first execution at or after this hour of the day does the work; every other execution exits')
, (N'MaintainPartitions', N'DeleteOrphanedSQLText',         1, 0,          1, N'1 = delete the statement texts that no row references any more: those without a reference count in SqlBLT.ref_counts')
, (N'MaintainPartitions', N'DeleteOrphanedQPlans',          1, 0,          1, N'1 = delete the query plans that no row references any more: those without a reference count in SqlBLT.ref_counts')
, (N'MaintainPartitions', N'MaxRetriesPerDay',              3, 0,        100, N'after a failed execution: the number of further executions of that day that try again; 0 = none before the next day')
, (N'MaintainPartitions', N'RebuildRefCountsDayOfMonth',    0, 0,         31, N'1 to 31: the execution of that day of every month rebuilds the reference counts from the rows (in a month with fewer days: on its last day); 0 = no monthly rebuild')
, (N'MaintainPartitions', N'RebuildRefCountsDayOfWeek',     0, 0,          7, N'1 = Monday to 7 = Sunday: the execution of that day of every week rebuilds the reference counts from the rows; 0 = no weekly rebuild');
create table SqlBLT.agg_dimension (
    bit                            smallint         not null                -- the dimension's bit; a set's set_id is the sum of the bits of its dimensions
  , name                           varchar(20)      not null
  , key_columns                    varchar(60)      not null                -- the key column(s) in the aggregate tables
  , source_columns                 varchar(60)      not null                -- in SqlBLT.session_base
  , ref_table                      varchar(20)      not null                -- where a key is rendered: ref_value, ref_sqltext or ref_qplan
  , ref_attributes                 varchar(20)      not null                -- ref_type.bpat_id of the dictionary attribute(s); '' for a store table
  , description                    varchar(200)     not null
  , constraint pk_agg_dimension primary key clustered (bit)
);
insert SqlBLT.agg_dimension (bit, name, key_columns, source_columns, ref_table, ref_attributes, description) values
  (1, 'database', 'database_id', 'conn_db_id', 'ref_value', '4', 'the session''s database')
, (2, 'object', 'wait_dbname_id, wait_schname_id, wait_objname_id', 'wait_dbname_id, wait_schname_id, wait_objname_id', 'ref_value', '7, 8, 9', 'the waited resource''s database, schema and object')
, (4, 'application', 'program_name_id', 'program_name_id', 'ref_value', '24', 'program_name of the session')
, (8, 'query', 'sqltextid', 'sqltextid', 'ref_sqltext', '', 'the text template of the statement')
, (16, 'host', 'host_name_id', 'host_name_id', 'ref_value', '23', 'host_name of the session')
, (32, 'login', 'login_name_id', 'login_name_id', 'ref_value', '26', 'login_name of the session')
, (64, 'wait type', 'wait_type_id', 'wait_type_id', 'ref_value', '16', 'wait_type of the request')
, (128, 'plan', 'qplanid', 'qplanid', 'ref_qplan', '', 'the plan template of the statement')
, (256, 'BLT', 'blt', 'BLT', '', '', 'the row''s role at the poll: B blocked, T head blocker, L long running')
, (512, 'resource type', 'resource_type_id', 'resource_type_id', 'ref_value', '20', 'resource_type of the request''s wait')
, (1024, 'request', 'request_id', 'session_id, last_req_start_time', 'ref_request', '', 'the request: its session and start time (SqlBLT.ref_request)');
create table SqlBLT.agg_set (
    set_id                         smallint         not null                -- the sum of the bits of the set's dimensions
  , name                           varchar(60)      not null
  , has_database                   bit              not null                -- bit 1
  , has_object                     bit              not null                -- bit 2
  , has_application                bit              not null                -- bit 4
  , has_query                      bit              not null                -- bit 8
  , has_host                       bit              not null                -- bit 16
  , has_login                      bit              not null                -- bit 32
  , has_wait_type                  bit              not null                -- bit 64
  , has_plan                       bit              not null                -- bit 128
  , has_blt                        bit              not null                -- bit 256
  , has_resource_type              bit              not null                -- bit 512
  , has_request                    bit              not null                -- bit 1024
  , at_second                      bit              not null                -- the grains the set is stored at
  , at_minute                      bit              not null
  , at_hour                        bit              not null
  , at_day                         bit              not null
  , enabled                        bit              not null                -- 0 = not computed from the next batch on
  , description                    varchar(200)     not null default ''
  , constraint pk_agg_set primary key clustered (set_id)
  , constraint ck_agg_set_bits check (set_id = has_database * 1 + has_object * 2 + has_application * 4 + has_query * 8 + has_host * 16 + has_login * 32 + has_wait_type * 64 + has_plan * 128 + has_blt * 256 + has_resource_type * 512 + has_request * 1024)
);
insert SqlBLT.agg_set (set_id, name, has_database, has_object, has_application, has_query, has_host, has_login, has_wait_type, has_plan, has_blt, has_resource_type, has_request, at_second, at_minute, at_hour, at_day, enabled) values
  (16,  'host',                0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1)
, (32,  'login',               0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1)
, (2,   'object',              0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1)
, (64,  'wait type',           0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1)
, (66,  'object + wait type',  0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1)
, (1,   'database',            1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (4,   'application',         0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (3,   'database + object',   1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (36,  'login + application', 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (20,  'host + application',  0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (8,   'query',               0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (9,   'database + query',    1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (12,  'application + query', 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1)
, (255, 'all dimensions',      1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 1, 1, 1)
, (1917, 'BLT statement',      1, 0, 1, 1, 1, 1, 1, 0, 1, 1, 1, 0, 1, 1, 1, 1);   -- the SqlBLT Portal report: one row per request, statement, role, wait type and resource type per bucket
/* The aggregate tables SqlBLT.agg_second, agg_minute, agg_hour and agg_day hold one row per bucket and key of a set. Their
   clustered primary key leads with the set, then the bucket's time, then the set's keys, and is aligned with the table's
   partitions (by agg_time): a reader of one set over a range of time seeks that range, and SqlBLT.Aggregate seeks a row by its
   whole key inside the partition it names. */
create table SqlBLT.agg_second (
    agg_time                       datetime         not null                -- the second the row covers: the poll times truncated to the second; partitioning column
  , set_id                         smallint         not null                -- agg_set.set_id
  , database_id                    int              not null default -1    -- conn_db_id; -1 when the set lacks the dimension (bit 1)
  , wait_dbname_id                 int              not null default -1    -- bit 2
  , wait_schname_id                int              not null default -1    -- bit 2
  , wait_objname_id                int              not null default -1    -- bit 2
  , program_name_id                int              not null default -1    -- bit 4
  , sqltextid                      int              not null default -1    -- bit 8
  , host_name_id                   int              not null default -1    -- bit 16
  , login_name_id                  int              not null default -1    -- bit 32
  , wait_type_id                   int              not null default -1    -- bit 64
  , qplanid                        int              not null default -1    -- bit 128
  , blt                            char(1)          not null default '-'   -- bit 256: B, T or L; '-' when the set lacks the dimension
  , resource_type_id               int              not null default -1    -- bit 512
  , request_id                     int              not null default -1    -- bit 1024: SqlBLT.ref_request
  , samples                        int              not null default 0     -- rows: B, T and L
  , polls_present                  int              not null default 0     -- polls of the row's agg_time interval in which the group had a row
  , sessions_max                   int              not null default 0     -- the most rows of the group in one poll
  , session_seconds                bigint           not null default 0     -- sum of the poll gaps of the rows, in seconds
  , wait_ms                        bigint           not null default 0     -- sum of req_wait_ms_inc: the requests' wait in the poll windows
  , wait_ms_max                    bigint           not null default 0     -- the largest wait_time_ms sampled
  , elapsed_ms_max                 bigint           not null default 0     -- the largest elapsed_ms sampled
  , cpu_ms                         bigint           not null default 0     -- sum of req_cpu_ms_inc
  , logical_reads                  bigint           not null default 0     -- sum of req_logical_reads_inc
  , physical_reads                 bigint           not null default 0     -- sum of req_phys_reads_inc
  , writes                         bigint           not null default 0     -- sum of req_writes_inc
  , child_wait_ms                  bigint           not null default 0     -- sum of child_wait_ms_inc: the wait of the requests blocked under the rows' sessions, in the poll windows
  , child_wait_ms_max              bigint           not null default 0     -- the largest child_wait_ms sampled
  , stmt_wait_ms                   bigint           null                   -- sum of stmt_wait_ms_inc; a statement sum is null while no row has added to it
  , stmt_cpu_ms                    bigint           null                   -- sum of stmt_cpu_ms_inc (first samples by SqlBLT.Aggregate @StatementFirstSampleNull)
  , stmt_logical_reads             bigint           null                   -- sum of stmt_logical_reads_inc (likewise)
  , stmt_physical_reads            bigint           null                   -- sum of stmt_phys_reads_inc (likewise)
  , stmt_writes                    bigint           null                   -- sum of stmt_writes_inc (likewise)
  , constraint pk_agg_second primary key clustered (set_id, agg_time, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id) with (data_compression = page) on psSqlBLTSecond (agg_time)
);
create table SqlBLT.agg_minute (
    agg_time                       datetime         not null                -- the minute the row covers: the poll times truncated to the minute; partitioning column
  , set_id                         smallint         not null                -- agg_set.set_id
  , database_id                    int              not null default -1    -- conn_db_id; -1 when the set lacks the dimension (bit 1)
  , wait_dbname_id                 int              not null default -1    -- bit 2
  , wait_schname_id                int              not null default -1    -- bit 2
  , wait_objname_id                int              not null default -1    -- bit 2
  , program_name_id                int              not null default -1    -- bit 4
  , sqltextid                      int              not null default -1    -- bit 8
  , host_name_id                   int              not null default -1    -- bit 16
  , login_name_id                  int              not null default -1    -- bit 32
  , wait_type_id                   int              not null default -1    -- bit 64
  , qplanid                        int              not null default -1    -- bit 128
  , blt                            char(1)          not null default '-'   -- bit 256: B, T or L; '-' when the set lacks the dimension
  , resource_type_id               int              not null default -1    -- bit 512
  , request_id                     int              not null default -1    -- bit 1024: SqlBLT.ref_request
  , samples                        int              not null default 0     -- rows: B, T and L
  , polls_present                  int              not null default 0     -- polls of the row's agg_time interval in which the group had a row
  , sessions_max                   int              not null default 0     -- the most rows of the group in one poll
  , session_seconds                bigint           not null default 0     -- sum of the poll gaps of the rows, in seconds
  , wait_ms                        bigint           not null default 0     -- sum of req_wait_ms_inc: the requests' wait in the poll windows
  , wait_ms_max                    bigint           not null default 0     -- the largest wait_time_ms sampled
  , elapsed_ms_max                 bigint           not null default 0     -- the largest elapsed_ms sampled
  , cpu_ms                         bigint           not null default 0     -- sum of req_cpu_ms_inc
  , logical_reads                  bigint           not null default 0     -- sum of req_logical_reads_inc
  , physical_reads                 bigint           not null default 0     -- sum of req_phys_reads_inc
  , writes                         bigint           not null default 0     -- sum of req_writes_inc
  , child_wait_ms                  bigint           not null default 0     -- sum of child_wait_ms_inc: the wait of the requests blocked under the rows' sessions, in the poll windows
  , child_wait_ms_max              bigint           not null default 0     -- the largest child_wait_ms sampled
  , stmt_wait_ms                   bigint           null                   -- sum of stmt_wait_ms_inc; a statement sum is null while no row has added to it
  , stmt_cpu_ms                    bigint           null                   -- sum of stmt_cpu_ms_inc (first samples by SqlBLT.Aggregate @StatementFirstSampleNull)
  , stmt_logical_reads             bigint           null                   -- sum of stmt_logical_reads_inc (likewise)
  , stmt_physical_reads            bigint           null                   -- sum of stmt_phys_reads_inc (likewise)
  , stmt_writes                    bigint           null                   -- sum of stmt_writes_inc (likewise)
  , constraint pk_agg_minute primary key clustered (set_id, agg_time, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id) with (data_compression = page) on psSqlBLTMinute (agg_time)
);
create table SqlBLT.agg_hour (
    agg_time                       datetime         not null                -- the hour the row covers: the poll times truncated to the hour; partitioning column
  , set_id                         smallint         not null                -- agg_set.set_id
  , database_id                    int              not null default -1    -- conn_db_id; -1 when the set lacks the dimension (bit 1)
  , wait_dbname_id                 int              not null default -1    -- bit 2
  , wait_schname_id                int              not null default -1    -- bit 2
  , wait_objname_id                int              not null default -1    -- bit 2
  , program_name_id                int              not null default -1    -- bit 4
  , sqltextid                      int              not null default -1    -- bit 8
  , host_name_id                   int              not null default -1    -- bit 16
  , login_name_id                  int              not null default -1    -- bit 32
  , wait_type_id                   int              not null default -1    -- bit 64
  , qplanid                        int              not null default -1    -- bit 128
  , blt                            char(1)          not null default '-'   -- bit 256: B, T or L; '-' when the set lacks the dimension
  , resource_type_id               int              not null default -1    -- bit 512
  , request_id                     int              not null default -1    -- bit 1024: SqlBLT.ref_request
  , samples                        int              not null default 0     -- rows: B, T and L
  , polls_present                  int              not null default 0     -- polls of the row's agg_time interval in which the group had a row
  , sessions_max                   int              not null default 0     -- the most rows of the group in one poll
  , session_seconds                bigint           not null default 0     -- sum of the poll gaps of the rows, in seconds
  , wait_ms                        bigint           not null default 0     -- sum of req_wait_ms_inc: the requests' wait in the poll windows
  , wait_ms_max                    bigint           not null default 0     -- the largest wait_time_ms sampled
  , elapsed_ms_max                 bigint           not null default 0     -- the largest elapsed_ms sampled
  , cpu_ms                         bigint           not null default 0     -- sum of req_cpu_ms_inc
  , logical_reads                  bigint           not null default 0     -- sum of req_logical_reads_inc
  , physical_reads                 bigint           not null default 0     -- sum of req_phys_reads_inc
  , writes                         bigint           not null default 0     -- sum of req_writes_inc
  , child_wait_ms                  bigint           not null default 0     -- sum of child_wait_ms_inc: the wait of the requests blocked under the rows' sessions, in the poll windows
  , child_wait_ms_max              bigint           not null default 0     -- the largest child_wait_ms sampled
  , stmt_wait_ms                   bigint           null                   -- sum of stmt_wait_ms_inc; a statement sum is null while no row has added to it
  , stmt_cpu_ms                    bigint           null                   -- sum of stmt_cpu_ms_inc (first samples by SqlBLT.Aggregate @StatementFirstSampleNull)
  , stmt_logical_reads             bigint           null                   -- sum of stmt_logical_reads_inc (likewise)
  , stmt_physical_reads            bigint           null                   -- sum of stmt_phys_reads_inc (likewise)
  , stmt_writes                    bigint           null                   -- sum of stmt_writes_inc (likewise)
  , constraint pk_agg_hour primary key clustered (set_id, agg_time, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id) with (data_compression = page) on psSqlBLTHour (agg_time)
);
create table SqlBLT.agg_day (
    agg_time                       datetime         not null                -- the day the row covers: the poll times truncated to the day; partitioning column
  , set_id                         smallint         not null                -- agg_set.set_id
  , database_id                    int              not null default -1    -- conn_db_id; -1 when the set lacks the dimension (bit 1)
  , wait_dbname_id                 int              not null default -1    -- bit 2
  , wait_schname_id                int              not null default -1    -- bit 2
  , wait_objname_id                int              not null default -1    -- bit 2
  , program_name_id                int              not null default -1    -- bit 4
  , sqltextid                      int              not null default -1    -- bit 8
  , host_name_id                   int              not null default -1    -- bit 16
  , login_name_id                  int              not null default -1    -- bit 32
  , wait_type_id                   int              not null default -1    -- bit 64
  , qplanid                        int              not null default -1    -- bit 128
  , blt                            char(1)          not null default '-'   -- bit 256: B, T or L; '-' when the set lacks the dimension
  , resource_type_id               int              not null default -1    -- bit 512
  , request_id                     int              not null default -1    -- bit 1024: SqlBLT.ref_request
  , samples                        int              not null default 0     -- rows: B, T and L
  , polls_present                  int              not null default 0     -- polls of the row's agg_time interval in which the group had a row
  , sessions_max                   int              not null default 0     -- the most rows of the group in one poll
  , session_seconds                bigint           not null default 0     -- sum of the poll gaps of the rows, in seconds
  , wait_ms                        bigint           not null default 0     -- sum of req_wait_ms_inc: the requests' wait in the poll windows
  , wait_ms_max                    bigint           not null default 0     -- the largest wait_time_ms sampled
  , elapsed_ms_max                 bigint           not null default 0     -- the largest elapsed_ms sampled
  , cpu_ms                         bigint           not null default 0     -- sum of req_cpu_ms_inc
  , logical_reads                  bigint           not null default 0     -- sum of req_logical_reads_inc
  , physical_reads                 bigint           not null default 0     -- sum of req_phys_reads_inc
  , writes                         bigint           not null default 0     -- sum of req_writes_inc
  , child_wait_ms                  bigint           not null default 0     -- sum of child_wait_ms_inc: the wait of the requests blocked under the rows' sessions, in the poll windows
  , child_wait_ms_max              bigint           not null default 0     -- the largest child_wait_ms sampled
  , stmt_wait_ms                   bigint           null                   -- sum of stmt_wait_ms_inc; a statement sum is null while no row has added to it
  , stmt_cpu_ms                    bigint           null                   -- sum of stmt_cpu_ms_inc (first samples by SqlBLT.Aggregate @StatementFirstSampleNull)
  , stmt_logical_reads             bigint           null                   -- sum of stmt_logical_reads_inc (likewise)
  , stmt_physical_reads            bigint           null                   -- sum of stmt_phys_reads_inc (likewise)
  , stmt_writes                    bigint           null                   -- sum of stmt_writes_inc (likewise)
  , constraint pk_agg_day primary key clustered (set_id, agg_time, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id) with (data_compression = page) on psSqlBLTDay (agg_time)
);
create table SqlBLT.ref_request (
    request_id                     integer          not null identity(1,1)  -- the request dimension's key (bit 1024)
  , session_id                     smallint         null                    -- with last_req_start: the request as SQL Server reports it; null in the row of the key -1 alone
  , last_req_start                 datetime         null
  , first_now                      datetime         null                    -- its first and last poll
  , last_now                       datetime         null
  , sqltextid_first                integer          null                   -- its statement at those polls (ref_sqltext.sqltextid)
  , sqltextid_last                 integer          null
  , qplanid_last                   integer          null                   -- ref_qplan.qplanid
  , constraint pk_ref_request primary key clustered (request_id)
  , constraint ck_ref_request_none check (request_id = -1 or (session_id is not null and first_now is not null and last_now is not null))
);
create unique index ux_ref_request on SqlBLT.ref_request (session_id, last_req_start);
set identity_insert SqlBLT.ref_request on; insert SqlBLT.ref_request (request_id) values (-1); set identity_insert SqlBLT.ref_request off;
create table SqlBLT.log_aggregate (
    aggregate_id                   integer          not null identity(1,1)
  , started                        datetime         not null
  , ended                          datetime         null                    -- null until the batch ends
  , version                        char(13)         not null
  , polls_from                     datetime         not null                -- the batch window: the polls of SqlBLT.log_capture from this time
  , polls_to                       datetime         not null                -- to this one; the last completed batch's polls_to is where the next batch starts
  , polls                          int              not null
  , rows_read                      int              null                    -- session_base rows of the window
  , rows_second                    int              null                    -- aggregate rows updated or inserted, per grain
  , rows_minute                    int              null
  , rows_hour                      int              null
  , rows_day                       int              null
  , ms_read                        int              null
  , ms_group                       int              null
  , ms_write                       int              null
  , outcome                        varchar(10)      not null default ''     -- started, completed, failed
  , error_message                  nvarchar(2048)   null                    -- of a failed batch
  , ms_total                       int              null                    -- milliseconds from started to ended
  , constraint pk_log_aggregate primary key clustered (aggregate_id)
);
create table SqlBLT.config_version (
    version                        char(13)         not null                -- the SqlBLT version installed; the latest by installed is what SqlBLT.Collect, Aggregate and MaintainPartitions record in their log rows
  , installed                      datetime         not null                -- when it was installed, or upgraded to
  , upgraded_from                  char(13)         null                   -- the version an upgrade replaced; null for a fresh installation
  , constraint pk_config_version primary key clustered (version)
);
insert SqlBLT.config_version (version, installed, upgraded_from) values ('20261130.1.2', getdate(), null);
/* the metrics: SqlBLT.metric names what SqlBLT.CollectMetrics collects every run of the SqlBLT_Metrics job and what the reports show by
   default (shown); a row is a wait type group (source W, the LIKE pattern of the wait types summed, or X for the totals), a performance
   counter (C: the object after the instance prefix, the counter, its instance, or every instance summed when none is named, and the
   base counter of a ratio or average), CPU from the scheduler monitor ring buffer (R) or sys.dm_db_resource_stats on Azure SQL Database
   (A), the schedulers (S), memory (M), sessions and requests (Q), tempdb space (T) or file IO per database (F, one row per database:
   scope_id is the database_id). kind G is a gauge stored as sampled, D the growth of a cumulative value over the interval since the
   previous run, A the growth of a value over the growth of its base. SqlBLT.metric_wait_skip lists the benign wait types left out of
   the totals, SqlBLT.metric_state holds the previous run's cumulative values, SqlBLT.metric_base the rows (on psSqlBLTMetric) and
   metric_minute, metric_hour and metric_day their aggregates (samples and seconds summed, the sum, minimum, maximum and last value: a D
   metric's rate at a grain is value_sum / seconds, a gauge's average value_sum / samples); SqlBLT.log_metrics has one row per run and
   SqlBLT.log_metrics_aggregate one per aggregation batch. The metric tables have partition functions of their own (pfSqlBLTMetric,
   pfSqlBLTMetricMinute, pfSqlBLTMetricHour, pfSqlBLTMetricDay), so that SqlBLT.config_partition retains them apart from the other
   tables. */
create table SqlBLT.metric (
    metric_id                      smallint         not null
  , name                           nvarchar(128)    not null                -- as the reports show it
  , category                       varchar(16)      not null                -- wait, counter, cpu, scheduler, memory, session, tempdb, io
  , source                         char(1)          not null                -- W, X, C, R, A, S, M, Q, T, F (see above)
  , kind                           char(1)          not null                -- G gauge, D delta, A average
  , unit                           varchar(16)      not null                -- ms, /s (a delta per second), count, %, KB, MB, pages, s
  , pattern                        nvarchar(128)    null                    -- W: the LIKE pattern of the wait types summed
  , object_name                    nvarchar(128)    null                    -- C: the counter object after SQLServer: or MSSQL$name:
  , counter_name                   nvarchar(128)    null                    -- C: the counter
  , instance_name                  nvarchar(128)    null                    -- C: its instance ('' for none, _Total); null = every instance of the counter, summed
  , base_counter                   nvarchar(128)    null                    -- C: the base counter of a ratio (G) or average (A)
  , per_database                   bit              not null default 0     -- F: one row per database, scope_id = database_id
  , enabled                        bit              not null default 1     -- collected
  , shown                          bit              not null default 0     -- in the reports' default band
  , sort_order                     smallint         not null default 0
  , description                    nvarchar(400)    not null default ''
  , constraint pk_metric primary key clustered (metric_id)
  , constraint ck_metric_kind check (kind in ('G', 'D', 'A'))
  , constraint ck_metric_source check (source in ('W', 'X', 'C', 'R', 'A', 'S', 'M', 'Q', 'T', 'F'))
);
create table SqlBLT.metric_wait_skip (
    pattern                        nvarchar(128)    not null                -- a LIKE pattern of benign wait types, left out of the totals
  , constraint pk_metric_wait_skip primary key clustered (pattern)
);
create table SqlBLT.metric_state (
    metric_id                      smallint         not null                -- 0 with scope 0: the previous run (sampled) and the instance start time (raw)
  , scope_id                       int              not null
  , sampled                        datetime         not null
  , raw                            float            null                    -- the cumulative value sampled
  , raw_base                       float            null                    -- and its base, for an average
  , constraint pk_metric_state primary key clustered (metric_id, scope_id)
);
create table SqlBLT.metric_scope (
    scope_id                       int              not null                -- the database_id of a per-database metric; 0 = the instance: the scope of the other metrics
  , name                           sysname          null                    -- its name, kept so that a restored copy still names it; null in the row of scope 0 alone
  , first_seen                     datetime         null
  , last_seen                      datetime         null
  , constraint pk_metric_scope primary key clustered (scope_id)
  , constraint ck_metric_scope_none check (scope_id = 0 or (name is not null and first_seen is not null and last_seen is not null))
);
insert SqlBLT.metric_scope (scope_id) values (0);
create table SqlBLT.metric_base (
    [now]                          datetime         not null                -- the run; partitioning column (psSqlBLTMetric)
  , metric_id                      smallint         not null
  , scope_id                       int              not null default 0     -- 0, or the database_id of a per-database metric
  , value                          float            not null                -- G: the value sampled; D: the growth over the interval; A: the average over the interval
  , seconds                        int              not null default 0     -- D and A: the interval the value covers
  , constraint pk_metric_base primary key clustered ([now], metric_id, scope_id) with (data_compression = page) on psSqlBLTMetric ([now])
);
/* SqlBLT.metric_minute, metric_hour and metric_day hold one row per bucket, metric and scope. Their clustered primary key leads
   with the metric and the scope, then the bucket's time, and is aligned with the table's partitions (by agg_time): a reader of
   some metrics over a range of time seeks each of them, and SqlBLT.AggregateMetrics seeks a row by its whole key inside the
   partition it names. */
create table SqlBLT.metric_minute (
    agg_time                       datetime         not null                -- the minute the row covers; partitioning column
  , metric_id                     smallint         not null
  , scope_id                       int              not null
  , samples                        int              not null                -- rows of metric_base
  , seconds                        int              not null                -- their intervals summed (D and A)
  , value_sum                      float            not null
  , value_min                      float            not null
  , value_max                      float            not null
  , value_last                     float            not null                -- the value of the latest run
  , constraint pk_metric_minute primary key clustered (metric_id, scope_id, agg_time) with (data_compression = page) on psSqlBLTMetricMinute (agg_time)
);
create table SqlBLT.metric_hour (
    agg_time                       datetime         not null                -- the hour the row covers; partitioning column
  , metric_id                     smallint         not null
  , scope_id                       int              not null
  , samples                        int              not null                -- rows of metric_base
  , seconds                        int              not null                -- their intervals summed (D and A)
  , value_sum                      float            not null
  , value_min                      float            not null
  , value_max                      float            not null
  , value_last                     float            not null                -- the value of the latest run
  , constraint pk_metric_hour primary key clustered (metric_id, scope_id, agg_time) with (data_compression = page) on psSqlBLTMetricHour (agg_time)
);
create table SqlBLT.metric_day (
    agg_time                       datetime         not null                -- the day the row covers; partitioning column
  , metric_id                     smallint         not null
  , scope_id                       int              not null
  , samples                        int              not null                -- rows of metric_base
  , seconds                        int              not null                -- their intervals summed (D and A)
  , value_sum                      float            not null
  , value_min                      float            not null
  , value_max                      float            not null
  , value_last                     float            not null                -- the value of the latest run
  , constraint pk_metric_day primary key clustered (metric_id, scope_id, agg_time) with (data_compression = page) on psSqlBLTMetricDay (agg_time)
);
create table SqlBLT.log_metrics (
    [now]                          datetime         not null                -- the run
  , version                        char(13)         not null
  , rows_written                   int              not null
  , seconds                        int              null                    -- the interval since the previous run; null when no deltas were stored
  , duration_ms                    int              not null
  , waits                          int              not null                -- wait groups, counters and file IO rows read
  , counters                       int              not null
  , io_rows                        int              not null
  , ms_waits                       int              null                   -- the phases: the wait statistics, the counters, the other sources, the file IO and the scopes, the store
  , ms_counters                    int              null
  , ms_other                       int              null
  , ms_io                          int              null
  , ms_store                       int              null
  , constraint pk_log_metrics primary key clustered ([now])
);
create table SqlBLT.log_metrics_aggregate (
    aggregate_id                   integer          not null identity(1,1)
  , started                        datetime         not null
  , ended                          datetime         null                    -- null until the batch ends
  , version                        char(13)         not null
  , polls_from                     datetime         not null                -- the batch window: the runs of SqlBLT.log_metrics from this time
  , polls_to                       datetime         not null                -- to this one
  , polls                          int              not null
  , rows_read                      int              null
  , rows_minute                    int              null
  , rows_hour                      int              null
  , rows_day                       int              null
  , outcome                        varchar(10)      not null default ''     -- started, completed, failed
  , error_message                  nvarchar(2048)   null                    -- of a failed batch
  , ms_total                       int              null                    -- milliseconds from started to ended
  , constraint pk_log_metrics_aggregate primary key clustered (aggregate_id)
);
create table SqlBLT.log_metrics_error (
    [now]                          datetime         not null                -- the run of SqlBLT.CollectMetrics that failed: it wrote no row to SqlBLT.log_metrics
  , error_number                   int              null
  , error_message                  nvarchar(2048)   null
  , constraint pk_log_metrics_error primary key clustered ([now])
);
insert SqlBLT.metric (metric_id, name, category, source, kind, unit, pattern, object_name, counter_name, instance_name, base_counter, per_database, enabled, shown, sort_order, description) values
  (1, N'Wait: SOS_SCHEDULER_YIELD', N'wait', N'W', N'D', N'ms', N'SOS[_]SCHEDULER[_]YIELD', null, null, null, null, 0, 1, 1, 1, N'CPU: runnable tasks giving up the scheduler')
, (2, N'Wait: ASYNC_NETWORK_IO', N'wait', N'W', N'D', N'ms', N'ASYNC[_]NETWORK[_]IO', null, null, null, null, 0, 1, 1, 2, N'the client not consuming results')
, (3, N'Wait: LCK (locks)', N'wait', N'W', N'D', N'ms', N'LCK[_]M[_]%', null, null, null, null, 0, 1, 1, 3, N'all lock waits')
, (4, N'Wait: LATCH', N'wait', N'W', N'D', N'ms', N'LATCH[_]%', null, null, null, null, 0, 1, 1, 4, N'non-buffer latches')
, (5, N'Wait: PAGELATCH', N'wait', N'W', N'D', N'ms', N'PAGELATCH[_]%', null, null, null, null, 0, 1, 1, 5, N'in-memory page latches (tempdb and hot pages)')
, (6, N'Wait: PAGEIOLATCH', N'wait', N'W', N'D', N'ms', N'PAGEIOLATCH[_]%', null, null, null, null, 0, 1, 1, 6, N'pages read from disk')
, (7, N'Wait: WRITELOG', N'wait', N'W', N'D', N'ms', N'WRITELOG', null, null, null, null, 0, 1, 1, 7, N'log writes at commit')
, (8, N'Wait: CXPACKET', N'wait', N'W', N'D', N'ms', N'CXPACKET', null, null, null, null, 0, 1, 1, 8, N'parallelism: producers')
, (9, N'Wait: CXCONSUMER', N'wait', N'W', N'D', N'ms', N'CXCONSUMER', null, null, null, null, 0, 1, 1, 9, N'parallelism: consumers')
, (10, N'Wait: CXSYNC', N'wait', N'W', N'D', N'ms', N'CXSYNC[_]%', null, null, null, null, 0, 1, 1, 10, N'parallelism synchronisation (2019 and later)')
, (11, N'Wait: BACKUPIO', N'wait', N'W', N'D', N'ms', N'BACKUPIO', null, null, null, null, 0, 1, 1, 11, N'backup IO')
, (12, N'Wait: RESOURCE_SEMAPHORE', N'wait', N'W', N'D', N'ms', N'RESOURCE[_]SEMAPHORE', null, null, null, null, 0, 1, 0, 12, N'memory grants')
, (13, N'Wait: RESOURCE_SEMAPHORE_QUERY_COMPILE', N'wait', N'W', N'D', N'ms', N'RESOURCE[_]SEMAPHORE[_]QUERY[_]COMPILE', null, null, null, null, 0, 1, 0, 13, N'compile memory')
, (14, N'Wait: THREADPOOL', N'wait', N'W', N'D', N'ms', N'THREADPOOL', null, null, null, null, 0, 1, 0, 14, N'worker thread starvation')
, (15, N'Wait: HADR_SYNC_COMMIT', N'wait', N'W', N'D', N'ms', N'HADR[_]SYNC[_]COMMIT', null, null, null, null, 0, 1, 0, 15, N'availability group synchronous commit')
, (16, N'Wait: IO_COMPLETION', N'wait', N'W', N'D', N'ms', N'IO[_]COMPLETION', null, null, null, null, 0, 1, 0, 16, N'non-data-page IO')
, (17, N'Wait: ASYNC_IO_COMPLETION', N'wait', N'W', N'D', N'ms', N'ASYNC[_]IO[_]COMPLETION', null, null, null, null, 0, 1, 0, 17, N'asynchronous IO (backups, file growth)')
, (18, N'Wait: LOGBUFFER', N'wait', N'W', N'D', N'ms', N'LOGBUFFER', null, null, null, null, 0, 1, 0, 18, N'log buffer space')
, (19, N'Wait: PREEMPTIVE', N'wait', N'W', N'D', N'ms', N'PREEMPTIVE[_]%', null, null, null, null, 0, 1, 0, 19, N'calls outside the scheduler (OS, backup, authentication)')
, (20, N'Wait: OLEDB', N'wait', N'W', N'D', N'ms', N'OLEDB', null, null, null, null, 0, 1, 0, 20, N'linked servers and some DMVs')
, (21, N'Wait: MEMORY_ALLOCATION_EXT', N'wait', N'W', N'D', N'ms', N'MEMORY[_]ALLOCATION[_]EXT', null, null, null, null, 0, 1, 0, 21, N'memory allocation')
, (22, N'Wait: RESERVED_MEMORY_ALLOCATION_EXT', N'wait', N'W', N'D', N'ms', N'RESERVED[_]MEMORY[_]ALLOCATION[_]EXT', null, null, null, null, 0, 1, 0, 22, N'reserved memory allocation')
, (23, N'Wait: total', N'wait', N'X', N'D', N'ms', null, null, null, null, null, 0, 1, 1, 23, N'every wait type but the benign ones of SqlBLT.metric_wait_skip')
, (24, N'Signal wait: total', N'wait', N'X', N'D', N'ms', null, null, null, null, null, 0, 1, 0, 24, N'time between the end of a wait and running again: CPU pressure')
, (25, N'Wait: other', N'wait', N'X', N'D', N'ms', null, null, null, null, null, 0, 1, 1, 25, N'the total less the tracked groups')
, (40, N'Batch Requests/sec', N'counter', N'C', N'D', N'/s', null, N'SQL Statistics', N'Batch Requests/sec', N'', null, 0, 1, 1, 40, N'')
, (41, N'SQL Compilations/sec', N'counter', N'C', N'D', N'/s', null, N'SQL Statistics', N'SQL Compilations/sec', N'', null, 0, 1, 0, 41, N'')
, (42, N'SQL Re-Compilations/sec', N'counter', N'C', N'D', N'/s', null, N'SQL Statistics', N'SQL Re-Compilations/sec', N'', null, 0, 1, 0, 42, N'')
, (43, N'User Connections', N'counter', N'C', N'G', N'count', null, N'General Statistics', N'User Connections', N'', null, 0, 1, 0, 43, N'')
, (44, N'Processes blocked', N'counter', N'C', N'G', N'count', null, N'General Statistics', N'Processes blocked', N'', null, 0, 1, 1, 44, N'')
, (45, N'Logins/sec', N'counter', N'C', N'D', N'/s', null, N'General Statistics', N'Logins/sec', N'', null, 0, 1, 0, 45, N'')
, (46, N'Page life expectancy', N'counter', N'C', N'G', N's', null, N'Buffer Manager', N'Page life expectancy', N'', null, 0, 1, 1, 46, N'')
, (47, N'Page reads/sec', N'counter', N'C', N'D', N'/s', null, N'Buffer Manager', N'Page reads/sec', N'', null, 0, 1, 0, 47, N'')
, (48, N'Page writes/sec', N'counter', N'C', N'D', N'/s', null, N'Buffer Manager', N'Page writes/sec', N'', null, 0, 1, 0, 48, N'')
, (49, N'Lazy writes/sec', N'counter', N'C', N'D', N'/s', null, N'Buffer Manager', N'Lazy writes/sec', N'', null, 0, 1, 0, 49, N'')
, (50, N'Checkpoint pages/sec', N'counter', N'C', N'D', N'/s', null, N'Buffer Manager', N'Checkpoint pages/sec', N'', null, 0, 1, 0, 50, N'')
, (51, N'Page lookups/sec', N'counter', N'C', N'D', N'/s', null, N'Buffer Manager', N'Page lookups/sec', N'', null, 0, 1, 0, 51, N'')
, (52, N'Memory Grants Pending', N'counter', N'C', N'G', N'count', null, N'Memory Manager', N'Memory Grants Pending', N'', null, 0, 1, 1, 52, N'')
, (53, N'Memory Grants Outstanding', N'counter', N'C', N'G', N'count', null, N'Memory Manager', N'Memory Grants Outstanding', N'', null, 0, 1, 0, 53, N'')
, (54, N'Total Server Memory (KB)', N'counter', N'C', N'G', N'KB', null, N'Memory Manager', N'Total Server Memory (KB)', N'', null, 0, 1, 0, 54, N'')
, (55, N'Target Server Memory (KB)', N'counter', N'C', N'G', N'KB', null, N'Memory Manager', N'Target Server Memory (KB)', N'', null, 0, 1, 0, 55, N'')
, (56, N'Transactions/sec', N'counter', N'C', N'D', N'/s', null, N'Databases', N'Transactions/sec', N'_Total', null, 0, 1, 1, 56, N'')
, (57, N'Log Flushes/sec', N'counter', N'C', N'D', N'/s', null, N'Databases', N'Log Flushes/sec', N'_Total', null, 0, 1, 0, 57, N'')
, (58, N'Log Flush Wait Time', N'counter', N'C', N'D', N'ms', null, N'Databases', N'Log Flush Wait Time', N'_Total', null, 0, 1, 1, 58, N'ms waited for log flushes')
, (59, N'Log Bytes Flushed/sec', N'counter', N'C', N'D', N'/s', null, N'Databases', N'Log Bytes Flushed/sec', N'_Total', null, 0, 1, 0, 59, N'bytes')
, (60, N'Active Transactions', N'counter', N'C', N'G', N'count', null, N'Databases', N'Active Transactions', N'_Total', null, 0, 1, 0, 60, N'')
, (61, N'Lock Requests/sec', N'counter', N'C', N'D', N'/s', null, N'Locks', N'Lock Requests/sec', N'_Total', null, 0, 1, 0, 61, N'')
, (62, N'Lock Waits/sec', N'counter', N'C', N'D', N'/s', null, N'Locks', N'Lock Waits/sec', N'_Total', null, 0, 1, 1, 62, N'')
, (63, N'Lock Wait Time (ms)', N'counter', N'C', N'D', N'ms', null, N'Locks', N'Lock Wait Time (ms)', N'_Total', null, 0, 1, 0, 63, N'')
, (64, N'Number of Deadlocks/sec', N'counter', N'C', N'D', N'/s', null, N'Locks', N'Number of Deadlocks/sec', N'_Total', null, 0, 1, 1, 64, N'')
, (65, N'Lock Timeouts/sec', N'counter', N'C', N'D', N'/s', null, N'Locks', N'Lock Timeouts/sec', N'_Total', null, 0, 1, 0, 65, N'')
, (66, N'Latch Waits/sec', N'counter', N'C', N'D', N'/s', null, N'Latches', N'Latch Waits/sec', N'', null, 0, 1, 0, 66, N'')
, (67, N'Average Latch Wait Time (ms)', N'counter', N'C', N'A', N'ms', null, N'Latches', N'Average Latch Wait Time (ms)', N'', N'Average Latch Wait Time Base', 0, 1, 0, 67, N'')
, (68, N'Total Latch Wait Time (ms)', N'counter', N'C', N'D', N'ms', null, N'Latches', N'Total Latch Wait Time (ms)', N'', null, 0, 1, 0, 68, N'')
, (69, N'Full Scans/sec', N'counter', N'C', N'D', N'/s', null, N'Access Methods', N'Full Scans/sec', N'', null, 0, 1, 0, 69, N'')
, (70, N'Page Splits/sec', N'counter', N'C', N'D', N'/s', null, N'Access Methods', N'Page Splits/sec', N'', null, 0, 1, 0, 70, N'')
, (71, N'Index Searches/sec', N'counter', N'C', N'D', N'/s', null, N'Access Methods', N'Index Searches/sec', N'', null, 0, 1, 0, 71, N'')
, (72, N'Forwarded Records/sec', N'counter', N'C', N'D', N'/s', null, N'Access Methods', N'Forwarded Records/sec', N'', null, 0, 1, 0, 72, N'')
, (73, N'Table Lock Escalations/sec', N'counter', N'C', N'D', N'/s', null, N'Access Methods', N'Table Lock Escalations/sec', N'', null, 0, 1, 0, 73, N'')
, (74, N'Plan cache hit ratio', N'counter', N'C', N'G', N'%', null, N'Plan Cache', N'Cache Hit Ratio', N'_Total', N'Cache Hit Ratio Base', 0, 1, 0, 74, N'')
, (75, N'Plan cache pages', N'counter', N'C', N'G', N'pages', null, N'Plan Cache', N'Cache Pages', N'_Total', null, 0, 1, 0, 75, N'')
, (76, N'Resource pool CPU usage %', N'counter', N'C', N'G', N'%', null, N'Resource Pool Stats', N'CPU usage %', null, N'CPU usage % base', 0, 1, 1, 76, N'every resource pool: each pool''s ratio over its base counter, summed')
, (77, N'Active parallel threads', N'counter', N'C', N'G', N'count', null, N'Workload Group Stats', N'Active parallel threads', null, null, 0, 1, 0, 77, N'every workload group, summed')
, (78, N'Queued requests', N'counter', N'C', N'G', N'count', null, N'Workload Group Stats', N'Queued requests', null, null, 0, 1, 0, 78, N'every workload group, summed')
, (79, N'Active requests (workload group)', N'counter', N'C', N'G', N'count', null, N'Workload Group Stats', N'Active requests', null, null, 0, 1, 0, 79, N'every workload group, summed')
, (80, N'Query optimizations/sec', N'counter', N'C', N'D', N'/s', null, N'Workload Group Stats', N'Query optimizations/sec', null, null, 0, 1, 0, 80, N'every workload group, summed')
, (81, N'Longest Transaction Running Time', N'counter', N'C', N'G', N's', null, N'Transactions', N'Longest Transaction Running Time', N'', null, 0, 1, 0, 81, N'')
, (82, N'Version Store Size (KB)', N'counter', N'C', N'G', N'KB', null, N'Transactions', N'Version Store Size (KB)', N'', null, 0, 1, 0, 82, N'')
, (83, N'Free Space in tempdb (KB)', N'counter', N'C', N'G', N'KB', null, N'Transactions', N'Free Space in tempdb (KB)', N'', null, 0, 1, 0, 83, N'')
, (84, N'Errors/sec', N'counter', N'C', N'D', N'/s', null, N'SQL Errors', N'Errors/sec', N'_Total', null, 0, 1, 0, 84, N'')
, (85, N'Temp Tables Creation Rate', N'counter', N'C', N'D', N'/s', null, N'General Statistics', N'Temp Tables Creation Rate', N'', null, 0, 1, 0, 85, N'')
, (86, N'Workfiles Created/sec', N'counter', N'C', N'D', N'/s', null, N'Access Methods', N'Workfiles Created/sec', N'', null, 0, 1, 0, 86, N'')
, (87, N'Worktables Created/sec', N'counter', N'C', N'D', N'/s', null, N'Access Methods', N'Worktables Created/sec', N'', null, 0, 1, 0, 87, N'')
, (88, N'Readahead pages/sec', N'counter', N'C', N'D', N'/s', null, N'Buffer Manager', N'Readahead pages/sec', N'', null, 0, 1, 0, 88, N'')
, (89, N'Background writer pages/sec', N'counter', N'C', N'D', N'/s', null, N'Buffer Manager', N'Background writer pages/sec', N'', null, 0, 1, 0, 89, N'')
, (90, N'AG log send queue (KB)', N'counter', N'C', N'G', N'KB', null, N'Database Replica', N'Log Send Queue', N'_Total', null, 0, 1, 0, 90, N'availability groups')
, (91, N'AG recovery queue (KB)', N'counter', N'C', N'G', N'KB', null, N'Database Replica', N'Recovery Queue', N'_Total', null, 0, 1, 0, 91, N'availability groups')
, (92, N'AG transaction delay (ms)', N'counter', N'C', N'G', N'ms', null, N'Database Replica', N'Transaction Delay', N'_Total', null, 0, 1, 0, 92, N'availability groups')
, (93, N'AG mirrored write transactions/sec', N'counter', N'C', N'D', N'/s', null, N'Database Replica', N'Mirrored Write Transactions/sec', N'_Total', null, 0, 1, 0, 93, N'availability groups')
, (100, N'SQL process CPU %', N'cpu', N'R', N'G', N'%', null, null, null, null, null, 0, 1, 1, 100, N'the scheduler monitor ring buffer, per minute')
, (101, N'Other process CPU %', N'cpu', N'R', N'G', N'%', null, null, null, null, null, 0, 1, 1, 101, N'CPU used by other processes')
, (102, N'System idle %', N'cpu', N'R', N'G', N'%', null, null, null, null, null, 0, 1, 0, 102, N'')
, (103, N'Azure average CPU %', N'cpu', N'A', N'G', N'%', null, null, null, null, null, 0, 1, 0, 103, N'Azure SQL Database: sys.dm_db_resource_stats')
, (104, N'Azure average data IO %', N'cpu', N'A', N'G', N'%', null, null, null, null, null, 0, 1, 0, 104, N'Azure SQL Database')
, (105, N'Azure average log write %', N'cpu', N'A', N'G', N'%', null, null, null, null, null, 0, 1, 0, 105, N'Azure SQL Database')
, (106, N'Azure average memory %', N'cpu', N'A', N'G', N'%', null, null, null, null, null, 0, 1, 0, 106, N'Azure SQL Database')
, (107, N'Azure max worker %', N'cpu', N'A', N'G', N'%', null, null, null, null, null, 0, 1, 0, 107, N'Azure SQL Database')
, (110, N'Runnable tasks', N'scheduler', N'S', N'G', N'count', null, null, null, null, null, 0, 1, 1, 110, N'tasks waiting for a scheduler: CPU queueing')
, (111, N'Pending disk IO', N'scheduler', N'S', N'G', N'count', null, null, null, null, null, 0, 1, 0, 111, N'')
, (112, N'Workers', N'scheduler', N'S', N'G', N'count', null, null, null, null, null, 0, 1, 0, 112, N'')
, (113, N'Tasks', N'scheduler', N'S', N'G', N'count', null, null, null, null, null, 0, 1, 0, 113, N'')
, (120, N'Memory grants waiting', N'memory', N'M', N'G', N'count', null, null, null, null, null, 0, 1, 0, 120, N'sys.dm_exec_query_resource_semaphores')
, (121, N'Memory grants granted', N'memory', N'M', N'G', N'count', null, null, null, null, null, 0, 1, 0, 121, N'')
, (122, N'Memory grants available (MB)', N'memory', N'M', N'G', N'MB', null, null, null, null, null, 0, 1, 0, 122, N'')
, (123, N'SQL memory in use (MB)', N'memory', N'M', N'G', N'MB', null, null, null, null, null, 0, 1, 0, 123, N'sys.dm_os_process_memory')
, (124, N'SQL memory utilization %', N'memory', N'M', N'G', N'%', null, null, null, null, null, 0, 1, 0, 124, N'')
, (130, N'User sessions', N'session', N'Q', N'G', N'count', null, null, null, null, null, 0, 1, 0, 130, N'')
, (131, N'Active user requests', N'session', N'Q', N'G', N'count', null, null, null, null, null, 0, 1, 1, 131, N'')
, (132, N'Blocked requests', N'session', N'Q', N'G', N'count', null, null, null, null, null, 0, 1, 1, 132, N'')
, (133, N'Suspended requests', N'session', N'Q', N'G', N'count', null, null, null, null, null, 0, 1, 0, 133, N'requests waiting')
, (140, N'tempdb version store (MB)', N'tempdb', N'T', N'G', N'MB', null, null, null, null, null, 0, 1, 0, 140, N'')
, (141, N'tempdb user objects (MB)', N'tempdb', N'T', N'G', N'MB', null, null, null, null, null, 0, 1, 0, 141, N'')
, (142, N'tempdb internal objects (MB)', N'tempdb', N'T', N'G', N'MB', null, null, null, null, null, 0, 1, 0, 142, N'')
, (143, N'tempdb free (MB)', N'tempdb', N'T', N'G', N'MB', null, null, null, null, null, 0, 1, 0, 143, N'')
, (150, N'Data file reads', N'io', N'F', N'D', N'count', null, null, null, null, null, 1, 1, 0, 150, N'per database')
, (151, N'Data file read MB', N'io', N'F', N'D', N'MB', null, null, null, null, null, 1, 1, 0, 151, N'per database')
, (152, N'Data file read stall (ms)', N'io', N'F', N'D', N'ms', null, null, null, null, null, 1, 1, 1, 152, N'per database; latency = stall / reads')
, (153, N'Data file writes', N'io', N'F', N'D', N'count', null, null, null, null, null, 1, 1, 0, 153, N'per database')
, (154, N'Data file write MB', N'io', N'F', N'D', N'MB', null, null, null, null, null, 1, 1, 0, 154, N'per database')
, (155, N'Data file write stall (ms)', N'io', N'F', N'D', N'ms', null, null, null, null, null, 1, 1, 0, 155, N'per database; latency = stall / writes')
, (156, N'Log file writes', N'io', N'F', N'D', N'count', null, null, null, null, null, 1, 1, 0, 156, N'per database')
, (157, N'Log file write MB', N'io', N'F', N'D', N'MB', null, null, null, null, null, 1, 1, 0, 157, N'per database')
, (158, N'Log file write stall (ms)', N'io', N'F', N'D', N'ms', null, null, null, null, null, 1, 1, 1, 158, N'per database; latency = stall / writes')
, (159, N'Log file reads', N'io', N'F', N'D', N'count', null, null, null, null, null, 1, 1, 0, 159, N'per database')
, (160, N'Log file read stall (ms)', N'io', N'F', N'D', N'ms', null, null, null, null, null, 1, 1, 0, 160, N'per database');
insert SqlBLT.metric_wait_skip (pattern) values (N'BROKER[_]%'), (N'CHECKPOINT[_]QUEUE'), (N'CHKPT'), (N'CLR[_]%'), (N'DBMIRROR%'), (N'DIRTY[_]PAGE[_]POLL'), (N'DISPATCHER[_]QUEUE[_]SEMAPHORE'), (N'FT[_]%'), (N'HADR[_]FILESTREAM[_]IOMGR[_]IOCOMPLETION'), (N'HADR[_]WORK[_]QUEUE'), (N'HADR[_]NOTIFICATION[_]DEQUEUE'), (N'HADR[_]TIMER[_]TASK'), (N'HADR[_]CLUSAPI[_]CALL'), (N'HADR[_]LOGCAPTURE[_]WAIT'), (N'KSOURCE[_]WAKEUP'), (N'LAZYWRITER[_]SLEEP'), (N'LOGMGR[_]QUEUE'), (N'ONDEMAND[_]TASK[_]QUEUE'), (N'PARALLEL[_]REDO[_]%'), (N'PREEMPTIVE[_]XE[_]%'), (N'PREEMPTIVE[_]SP[_]SERVER[_]DIAGNOSTICS%'), (N'PREEMPTIVE[_]HADR[_]LEASE[_]MECHANISM'), (N'PREEMPTIVE[_]OS[_]LIBRARYOPS'), (N'PWAIT[_]%'), (N'QDS[_]%'), (N'REQUEST[_]FOR[_]DEADLOCK[_]SEARCH'), (N'RESOURCE[_]QUEUE'), (N'SERVER[_]IDLE[_]CHECK'), (N'SLEEP[_]%'), (N'SNI[_]HTTP[_]ACCEPT'), (N'SOS[_]WORK[_]DISPATCHER'), (N'SP[_]SERVER[_]DIAGNOSTICS[_]SLEEP'), (N'SQLTRACE[_]%'), (N'STARTUP[_]DEPENDENCY[_]MANAGER'), (N'TRACEWRITE'), (N'UCS[_]SESSION[_]REGISTRATION'), (N'VDI[_]CLIENT[_]OTHER'), (N'WAITFOR'), (N'WAIT[_]FOR[_]RESULTS'), (N'WAIT[_]XTP[_]%'), (N'XE[_]%');

end
go

/* ===== SECTION 4: TABLE TYPES ===== */
begin
/* SqlBLT.sessions_rows
   The rows of one insert into SqlBLT.sessions, as the trigger hands them to SqlBLT.load_sessions: the view's columns. */
create type SqlBLT.sessions_rows as table (
    id                             int not null primary key
  , BLT                            char(1) null
  , session_id                     smallint null
  , blocked                        smallint null
  , topblock                       int null
  , req_status                     nvarchar(3072) null
  , session_status                 nvarchar(3072) null
  , open_trans                     int null
  , elapsed_ms                     bigint null
  , wait_time_ms                   bigint null
  , req_cpu_ms                     bigint null
  , req_logical_reads              bigint null
  , req_phys_reads                 bigint null
  , req_writes                     bigint null
  , mem_used                       bigint null
  , command                        nvarchar(3072) null
  , conn_dbid                      int null
  , conn_db                        nvarchar(3072) null
  , auth_dbid                      int null
  , auth_db                        nvarchar(3072) null
  , sqltext_source                 char(1) null
  , sqltext_objname                nvarchar(3072) null
  , wait_dbid                      bigint null
  , wait_dbname                    nvarchar(3072) null
  , wait_schname                   nvarchar(3072) null
  , wait_objname                   nvarchar(3072) null
  , wait_object_type               nvarchar(3072) null
  , wait_index_id                  int null
  , wait_indexname                 nvarchar(3072) null
  , wait_partition_number          int null
  , wait_filename                  nvarchar(3072) null
  , wait_filepath                  nvarchar(3072) null
  , wait_object_id                 bigint null
  , wait_file_id                   bigint null
  , wait_resource                  nvarchar(3072) null
  , last_wait_type                 nvarchar(3072) null
  , now                            datetime null
  , connect_time                   datetime null
  , last_req_end_time              datetime null
  , last_req_start_time            datetime null
  , wait_type                      nvarchar(3072) null
  , task_wait_type                 nvarchar(3072) null
  , task_wait_ms                   bigint null
  , is_user                        bit null
  , req_mode                       nvarchar(3072) null
  , tran_begin_time                datetime null
  , ms_since_tran_begin_time       bigint null
  , tran_name                      nvarchar(3072) null
  , is_implicit_tran               smallint null
  , resource_type                  nvarchar(3072) null
  , resource_subtype               nvarchar(3072) null
  , resource_description           nvarchar(3072) null
  , resource_associated_entity_id  bigint null
  , resource_lock_partition        int null
  , statement_start_offset         int null
  , statement_end_offset           int null
  , query_hash                     binary(8) null
  , query_plan_hash                binary(8) null
  , host_name                      nvarchar(3072) null
  , program_name                   nvarchar(3072) null
  , host_process_id                int null
  , client_version                 bigint null
  , client_interface_name          nvarchar(3072) null
  , login_name                     nvarchar(3072) null
  , tran_isolation_level           smallint null
  , lock_timeout                   int null
  , deadlock_priority              int null
  , net_transport                  nvarchar(3072) null
  , protocol_type                  nvarchar(3072) null
  , protocol_version               int null
  , encrypt_option                 nvarchar(3072) null
  , auth_scheme                    nvarchar(3072) null
  , node_affinity                  smallint null
  , conn_packet_reads              bigint null
  , conn_packet_writes             bigint null
  , conn_last_read                 datetime null
  , conn_last_write                datetime null
  , net_packet_size                int null
  , client_net_address             nvarchar(3072) null
  , client_tcp_port                int null
  , local_net_address              nvarchar(3072) null
  , local_tcp_port                 int null
  , sql_handle                     varbinary(64) null
  , secs_since_last_req_end        bigint null
  , isdbccpage                     smallint null
  , waittype                       binary(2) null
  , qplan_key                      char(18) null
  , plan_handle                    varbinary(64) null
  , sqltext_chash                  varchar(88) null
  , qplan_chash                    varchar(88) null
  , percent_complete               decimal(5,2) null
  , est_completion_time            bigint null
  , pass                           char(2) null
  , error_number                   int null
  , error_message                  nvarchar(3072) null
  , req_wait_ms_inc                bigint null
  , req_cpu_ms_inc                 bigint null
  , req_logical_reads_inc          bigint null
  , req_phys_reads_inc             bigint null
  , req_writes_inc                 bigint null
  , stmt_wait_ms_inc               bigint null
  , stmt_cpu_ms_inc                bigint null
  , stmt_logical_reads_inc         bigint null
  , stmt_phys_reads_inc            bigint null
  , stmt_writes_inc                bigint null
  , qplan_att_id                   int null
  , qplan_time_id                  int null
  , sqltext_parsed                 nvarchar(max) null
  , sqltext_unparsed               nvarchar(max) null
  , qplan_parsed                   nvarchar(max) null
  , qplan_unparsed                 nvarchar(max) null
);
end
go

/* ===== SECTION 5: VIEWS ===== */
begin
declare @sqlblt_batch nvarchar(max) = (select x.text from sys.dm_exec_requests r cross apply sys.dm_exec_sql_text(r.sql_handle) x where r.session_id = @@spid);
/*[[ SqlBLT.sessions ]]
/* SqlBLT.sessions
   The captured rows, one per sampled session and poll, with dictionary values, parsed and unparsed text and plan rendered;
   SqlBLT.Collect inserts through it. req_*_inc and stmt_*_inc: the work of the row's request and statement in the poll's window. */
create view SqlBLT.sessions
as
select   id = b.row_id
       , BLT = b.BLT
       , session_id = b.session_id
       , blocked = b.blocked
       , topblock = b.topblock
       , req_status = d1.bpat_value
       , session_status = d2.bpat_value
       , open_trans = b.open_trans
       , elapsed_ms = b.elapsed_ms
       , wait_time_ms = b.wait_time_ms
       , req_cpu_ms = b.req_cpu_ms
       , req_logical_reads = b.req_logical_reads
       , req_phys_reads = b.req_phys_reads
       , req_writes = b.req_writes
       , mem_used = b.mem_used
       , command = d3.bpat_value
       , conn_dbid = b.conn_dbid
       , conn_db = d4.bpat_value
       , auth_dbid = b.auth_dbid
       , auth_db = d5.bpat_value
       , sqltext_source = b.sqltext_source
       , sqltext_objname = d6.bpat_value
       , wait_dbid = b.wait_dbid
       , wait_dbname = d7.bpat_value
       , wait_schname = d8.bpat_value
       , wait_objname = d9.bpat_value
       , wait_object_type = d10.bpat_value
       , wait_index_id = b.wait_index_id
       , wait_indexname = d11.bpat_value
       , wait_partition_number = b.wait_partition_number
       , wait_filename = d12.bpat_value
       , wait_filepath = d13.bpat_value
       , wait_object_id = b.wait_object_id
       , wait_file_id = b.wait_file_id
       , wait_resource = d14.bpat_value
       , last_wait_type = d15.bpat_value
       , now = b.now
       , connect_time = b.connect_time
       , last_req_end_time = b.last_req_end_time
       , last_req_start_time = b.last_req_start_time
       , wait_type = d16.bpat_value
       , task_wait_type = d17.bpat_value
       , task_wait_ms = b.task_wait_ms
       , is_user = b.is_user
       , req_mode = d18.bpat_value
       , tran_begin_time = b.tran_begin_time
       , ms_since_tran_begin_time = b.ms_since_tran_begin_time
       , tran_name = d19.bpat_value
       , is_implicit_tran = b.is_implicit_tran
       , resource_type = d20.bpat_value
       , resource_subtype = d21.bpat_value
       , resource_description = d22.bpat_value
       , resource_associated_entity_id = b.resource_associated_entity_id
       , resource_lock_partition = b.resource_lock_partition
       , statement_start_offset = b.statement_start_offset
       , statement_end_offset = b.statement_end_offset
       , query_hash = b.query_hash
       , query_plan_hash = b.query_plan_hash
       , host_name = d23.bpat_value
       , program_name = d24.bpat_value
       , host_process_id = b.host_process_id
       , client_version = b.client_version
       , client_interface_name = d25.bpat_value
       , login_name = d26.bpat_value
       , tran_isolation_level = b.tran_isolation_level
       , lock_timeout = b.lock_timeout
       , deadlock_priority = b.deadlock_priority
       , net_transport = d27.bpat_value
       , protocol_type = d28.bpat_value
       , protocol_version = b.protocol_version
       , encrypt_option = d29.bpat_value
       , auth_scheme = d30.bpat_value
       , node_affinity = b.node_affinity
       , conn_packet_reads = b.conn_packet_reads
       , conn_packet_writes = b.conn_packet_writes
       , conn_last_read = b.conn_last_read
       , conn_last_write = b.conn_last_write
       , net_packet_size = b.net_packet_size
       , client_net_address = d31.bpat_value
       , client_tcp_port = b.client_tcp_port
       , local_net_address = d32.bpat_value
       , local_tcp_port = b.local_tcp_port
       , sql_handle = b.sql_handle
       , secs_since_last_req_end = b.secs_since_last_req_end
       , isdbccpage = b.isdbccpage
       , waittype = b.waittype
       , qplan_key = b.qplan_key
       , plan_handle = b.plan_handle
       , sqltext_chash = st.sqltext_chash
       , qplan_chash = qp.qplan_chash
       , percent_complete = b.percent_complete
       , est_completion_time = b.est_completion_time
       , pass = b.pass
       , error_number = b.error_number
       , error_message = d33.bpat_value
       , req_wait_ms_inc = b.req_wait_ms_inc
       , req_cpu_ms_inc = b.req_cpu_ms_inc
       , req_logical_reads_inc = b.req_logical_reads_inc
       , req_phys_reads_inc = b.req_phys_reads_inc
       , req_writes_inc = b.req_writes_inc
       , stmt_wait_ms_inc = b.stmt_wait_ms_inc
       , stmt_cpu_ms_inc = b.stmt_cpu_ms_inc
       , stmt_logical_reads_inc = b.stmt_logical_reads_inc
       , stmt_phys_reads_inc = b.stmt_phys_reads_inc
       , stmt_writes_inc = b.stmt_writes_inc
       , child_wait_ms = b.child_wait_ms
       , child_wait_ms_inc = b.child_wait_ms_inc
       , qplan_att_id = b.qplan_att_id
       , qplan_time_id = b.qplan_time_id
       , sqltext_parsed = convert(nvarchar(max), decompress(st.sqltext_parsed))
       , sqltext_unparsed = convert(nvarchar(max), decompress(st.sqltext_unparsed))
       , qplan_parsed = convert(nvarchar(max), decompress(qp.qplan_parsed))
       , qplan_unparsed = convert(nvarchar(max), decompress(qp.qplan_unparsed))
from     SqlBLT.session_base b
left join SqlBLT.ref_value d1 on d1.bpat_value_id = b.req_status_id
left join SqlBLT.ref_value d2 on d2.bpat_value_id = b.session_status_id
left join SqlBLT.ref_value d3 on d3.bpat_value_id = b.command_id
left join SqlBLT.ref_value d4 on d4.bpat_value_id = b.conn_db_id
left join SqlBLT.ref_value d5 on d5.bpat_value_id = b.auth_db_id
left join SqlBLT.ref_value d6 on d6.bpat_value_id = b.sqltext_objname_id
left join SqlBLT.ref_value d7 on d7.bpat_value_id = b.wait_dbname_id
left join SqlBLT.ref_value d8 on d8.bpat_value_id = b.wait_schname_id
left join SqlBLT.ref_value d9 on d9.bpat_value_id = b.wait_objname_id
left join SqlBLT.ref_value d10 on d10.bpat_value_id = b.wait_object_type_id
left join SqlBLT.ref_value d11 on d11.bpat_value_id = b.wait_indexname_id
left join SqlBLT.ref_value d12 on d12.bpat_value_id = b.wait_filename_id
left join SqlBLT.ref_value d13 on d13.bpat_value_id = b.wait_filepath_id
left join SqlBLT.ref_value d14 on d14.bpat_value_id = b.wait_resource_id
left join SqlBLT.ref_value d15 on d15.bpat_value_id = b.last_wait_type_id
left join SqlBLT.ref_value d16 on d16.bpat_value_id = b.wait_type_id
left join SqlBLT.ref_value d17 on d17.bpat_value_id = b.task_wait_type_id
left join SqlBLT.ref_value d18 on d18.bpat_value_id = b.req_mode_id
left join SqlBLT.ref_value d19 on d19.bpat_value_id = b.tran_name_id
left join SqlBLT.ref_value d20 on d20.bpat_value_id = b.resource_type_id
left join SqlBLT.ref_value d21 on d21.bpat_value_id = b.resource_subtype_id
left join SqlBLT.ref_value d22 on d22.bpat_value_id = b.resource_descr_id
left join SqlBLT.ref_value d23 on d23.bpat_value_id = b.host_name_id
left join SqlBLT.ref_value d24 on d24.bpat_value_id = b.program_name_id
left join SqlBLT.ref_value d25 on d25.bpat_value_id = b.client_interface_id
left join SqlBLT.ref_value d26 on d26.bpat_value_id = b.login_name_id
left join SqlBLT.ref_value d27 on d27.bpat_value_id = b.net_transport_id
left join SqlBLT.ref_value d28 on d28.bpat_value_id = b.protocol_type_id
left join SqlBLT.ref_value d29 on d29.bpat_value_id = b.encrypt_option_id
left join SqlBLT.ref_value d30 on d30.bpat_value_id = b.auth_scheme_id
left join SqlBLT.ref_value d31 on d31.bpat_value_id = b.client_net_addr_id
left join SqlBLT.ref_value d32 on d32.bpat_value_id = b.local_net_addr_id
left join SqlBLT.ref_value d33 on d33.bpat_value_id = b.error_message_id
left join SqlBLT.ref_sqltext   st on st.sqltextid = b.sqltextid
left join SqlBLT.ref_qplan qp on qp.qplanid   = b.qplanid;
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.sessions';
/*[[ SqlBLT.aggregate_second ]]
/* SqlBLT.aggregate_second
   SqlBLT.agg_second with its names rendered and the set's name. A key of a dimension the set lacks is -1 (blt '-') and its
   name null; the object is rendered as database.schema.object from the parts present; the request as session @ start. */
create view SqlBLT.aggregate_second
as
select   a.agg_time, a.set_id, set_name = s.name
       , a.blt
       , a.database_id, [database] = d1.bpat_value
       , a.wait_dbname_id, a.wait_schname_id, a.wait_objname_id
       , [object] = stuff(isnull(N'.' + d7.bpat_value, N'') + isnull(N'.' + d8.bpat_value, N'') + isnull(N'.' + d9.bpat_value, N''), 1, 1, N'')
       , a.program_name_id, application = d24.bpat_value
       , a.sqltextid, query = t.sqltextleading
       , a.host_name_id, host = d23.bpat_value
       , a.login_name_id, login = d26.bpat_value
       , a.wait_type_id, wait_type = d16.bpat_value
       , a.qplanid
       , a.resource_type_id, resource_type = d20.bpat_value
       , a.request_id, request = case when r.request_id is not null then convert(nvarchar(10), r.session_id) + N' @ ' + isnull(convert(nvarchar(23), r.last_req_start, 121), N'?') end
       , a.samples, a.polls_present, a.sessions_max, a.session_seconds, a.wait_ms, a.wait_ms_max, a.elapsed_ms_max
       , a.cpu_ms, a.logical_reads, a.physical_reads, a.writes
       , a.child_wait_ms, a.child_wait_ms_max
       , a.stmt_wait_ms, a.stmt_cpu_ms, a.stmt_logical_reads, a.stmt_physical_reads, a.stmt_writes
from     SqlBLT.agg_second a
join     SqlBLT.agg_set s on s.set_id = a.set_id
left join SqlBLT.ref_value d1 on d1.bpat_value_id = a.database_id
left join SqlBLT.ref_value d7 on d7.bpat_value_id = a.wait_dbname_id
left join SqlBLT.ref_value d8 on d8.bpat_value_id = a.wait_schname_id
left join SqlBLT.ref_value d9 on d9.bpat_value_id = a.wait_objname_id
left join SqlBLT.ref_value d24 on d24.bpat_value_id = a.program_name_id
left join SqlBLT.ref_sqltext t on t.sqltextid = a.sqltextid
left join SqlBLT.ref_value d23 on d23.bpat_value_id = a.host_name_id
left join SqlBLT.ref_value d26 on d26.bpat_value_id = a.login_name_id
left join SqlBLT.ref_value d16 on d16.bpat_value_id = a.wait_type_id
left join SqlBLT.ref_value d20 on d20.bpat_value_id = a.resource_type_id
left join SqlBLT.ref_request r on r.request_id = a.request_id;
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.aggregate_second';
/*[[ SqlBLT.aggregate_minute ]]
/* SqlBLT.aggregate_minute: as aggregate_second, over SqlBLT.agg_minute */
create view SqlBLT.aggregate_minute
as
select   a.agg_time, a.set_id, set_name = s.name
       , a.blt
       , a.database_id, [database] = d1.bpat_value
       , a.wait_dbname_id, a.wait_schname_id, a.wait_objname_id
       , [object] = stuff(isnull(N'.' + d7.bpat_value, N'') + isnull(N'.' + d8.bpat_value, N'') + isnull(N'.' + d9.bpat_value, N''), 1, 1, N'')
       , a.program_name_id, application = d24.bpat_value
       , a.sqltextid, query = t.sqltextleading
       , a.host_name_id, host = d23.bpat_value
       , a.login_name_id, login = d26.bpat_value
       , a.wait_type_id, wait_type = d16.bpat_value
       , a.qplanid
       , a.resource_type_id, resource_type = d20.bpat_value
       , a.request_id, request = case when r.request_id is not null then convert(nvarchar(10), r.session_id) + N' @ ' + isnull(convert(nvarchar(23), r.last_req_start, 121), N'?') end
       , a.samples, a.polls_present, a.sessions_max, a.session_seconds, a.wait_ms, a.wait_ms_max, a.elapsed_ms_max
       , a.cpu_ms, a.logical_reads, a.physical_reads, a.writes
       , a.child_wait_ms, a.child_wait_ms_max
       , a.stmt_wait_ms, a.stmt_cpu_ms, a.stmt_logical_reads, a.stmt_physical_reads, a.stmt_writes
from     SqlBLT.agg_minute a
join     SqlBLT.agg_set s on s.set_id = a.set_id
left join SqlBLT.ref_value d1 on d1.bpat_value_id = a.database_id
left join SqlBLT.ref_value d7 on d7.bpat_value_id = a.wait_dbname_id
left join SqlBLT.ref_value d8 on d8.bpat_value_id = a.wait_schname_id
left join SqlBLT.ref_value d9 on d9.bpat_value_id = a.wait_objname_id
left join SqlBLT.ref_value d24 on d24.bpat_value_id = a.program_name_id
left join SqlBLT.ref_sqltext t on t.sqltextid = a.sqltextid
left join SqlBLT.ref_value d23 on d23.bpat_value_id = a.host_name_id
left join SqlBLT.ref_value d26 on d26.bpat_value_id = a.login_name_id
left join SqlBLT.ref_value d16 on d16.bpat_value_id = a.wait_type_id
left join SqlBLT.ref_value d20 on d20.bpat_value_id = a.resource_type_id
left join SqlBLT.ref_request r on r.request_id = a.request_id;
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.aggregate_minute';
/*[[ SqlBLT.aggregate_hour ]]
/* SqlBLT.aggregate_hour: as aggregate_second, over SqlBLT.agg_hour */
create view SqlBLT.aggregate_hour
as
select   a.agg_time, a.set_id, set_name = s.name
       , a.blt
       , a.database_id, [database] = d1.bpat_value
       , a.wait_dbname_id, a.wait_schname_id, a.wait_objname_id
       , [object] = stuff(isnull(N'.' + d7.bpat_value, N'') + isnull(N'.' + d8.bpat_value, N'') + isnull(N'.' + d9.bpat_value, N''), 1, 1, N'')
       , a.program_name_id, application = d24.bpat_value
       , a.sqltextid, query = t.sqltextleading
       , a.host_name_id, host = d23.bpat_value
       , a.login_name_id, login = d26.bpat_value
       , a.wait_type_id, wait_type = d16.bpat_value
       , a.qplanid
       , a.resource_type_id, resource_type = d20.bpat_value
       , a.request_id, request = case when r.request_id is not null then convert(nvarchar(10), r.session_id) + N' @ ' + isnull(convert(nvarchar(23), r.last_req_start, 121), N'?') end
       , a.samples, a.polls_present, a.sessions_max, a.session_seconds, a.wait_ms, a.wait_ms_max, a.elapsed_ms_max
       , a.cpu_ms, a.logical_reads, a.physical_reads, a.writes
       , a.child_wait_ms, a.child_wait_ms_max
       , a.stmt_wait_ms, a.stmt_cpu_ms, a.stmt_logical_reads, a.stmt_physical_reads, a.stmt_writes
from     SqlBLT.agg_hour a
join     SqlBLT.agg_set s on s.set_id = a.set_id
left join SqlBLT.ref_value d1 on d1.bpat_value_id = a.database_id
left join SqlBLT.ref_value d7 on d7.bpat_value_id = a.wait_dbname_id
left join SqlBLT.ref_value d8 on d8.bpat_value_id = a.wait_schname_id
left join SqlBLT.ref_value d9 on d9.bpat_value_id = a.wait_objname_id
left join SqlBLT.ref_value d24 on d24.bpat_value_id = a.program_name_id
left join SqlBLT.ref_sqltext t on t.sqltextid = a.sqltextid
left join SqlBLT.ref_value d23 on d23.bpat_value_id = a.host_name_id
left join SqlBLT.ref_value d26 on d26.bpat_value_id = a.login_name_id
left join SqlBLT.ref_value d16 on d16.bpat_value_id = a.wait_type_id
left join SqlBLT.ref_value d20 on d20.bpat_value_id = a.resource_type_id
left join SqlBLT.ref_request r on r.request_id = a.request_id;
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.aggregate_hour';
/*[[ SqlBLT.aggregate_day ]]
/* SqlBLT.aggregate_day: as aggregate_second, over SqlBLT.agg_day */
create view SqlBLT.aggregate_day
as
select   a.agg_time, a.set_id, set_name = s.name
       , a.blt
       , a.database_id, [database] = d1.bpat_value
       , a.wait_dbname_id, a.wait_schname_id, a.wait_objname_id
       , [object] = stuff(isnull(N'.' + d7.bpat_value, N'') + isnull(N'.' + d8.bpat_value, N'') + isnull(N'.' + d9.bpat_value, N''), 1, 1, N'')
       , a.program_name_id, application = d24.bpat_value
       , a.sqltextid, query = t.sqltextleading
       , a.host_name_id, host = d23.bpat_value
       , a.login_name_id, login = d26.bpat_value
       , a.wait_type_id, wait_type = d16.bpat_value
       , a.qplanid
       , a.resource_type_id, resource_type = d20.bpat_value
       , a.request_id, request = case when r.request_id is not null then convert(nvarchar(10), r.session_id) + N' @ ' + isnull(convert(nvarchar(23), r.last_req_start, 121), N'?') end
       , a.samples, a.polls_present, a.sessions_max, a.session_seconds, a.wait_ms, a.wait_ms_max, a.elapsed_ms_max
       , a.cpu_ms, a.logical_reads, a.physical_reads, a.writes
       , a.child_wait_ms, a.child_wait_ms_max
       , a.stmt_wait_ms, a.stmt_cpu_ms, a.stmt_logical_reads, a.stmt_physical_reads, a.stmt_writes
from     SqlBLT.agg_day a
join     SqlBLT.agg_set s on s.set_id = a.set_id
left join SqlBLT.ref_value d1 on d1.bpat_value_id = a.database_id
left join SqlBLT.ref_value d7 on d7.bpat_value_id = a.wait_dbname_id
left join SqlBLT.ref_value d8 on d8.bpat_value_id = a.wait_schname_id
left join SqlBLT.ref_value d9 on d9.bpat_value_id = a.wait_objname_id
left join SqlBLT.ref_value d24 on d24.bpat_value_id = a.program_name_id
left join SqlBLT.ref_sqltext t on t.sqltextid = a.sqltextid
left join SqlBLT.ref_value d23 on d23.bpat_value_id = a.host_name_id
left join SqlBLT.ref_value d26 on d26.bpat_value_id = a.login_name_id
left join SqlBLT.ref_value d16 on d16.bpat_value_id = a.wait_type_id
left join SqlBLT.ref_value d20 on d20.bpat_value_id = a.resource_type_id
left join SqlBLT.ref_request r on r.request_id = a.request_id;
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.aggregate_day';
end
go

/* ===== SECTION 6: FUNCTIONS ===== */
begin
declare @sqlblt_batch nvarchar(max) = (select x.text from sys.dm_exec_requests r cross apply sys.dm_exec_sql_text(r.sql_handle) x where r.session_id = @@spid);
/*[[ SqlBLT.fnParseSQLJson_Interp ]]
/* SqlBLT.fnParseSQLJson_Interp (and, created from this definition below, SqlBLT.fnParseSQLJson_InMem)
   Parses one T-SQL batch in a single scan, character by character.
     @s                    the T-SQL text
     @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames
                           1 = names stay; 0 = database, schema or object names become ? in the text and null in the rows
     @ReturnObjects        1 (default) = the statement rows and the object rows are returned; 0 = they are not, and the parser
                           does not look for statements and objects (unless a name is masked, which needs the objects)
     @Deparameterise       1 (default) = the de-parameterised text is returned; 0 = it is not, and the parser writes no text
     @ReplaceParamChar     the text that replaces a literal, up to 32 characters (default ?); NULL or empty gives ?
   The result:
     @ReturnObjects = 1    one JSON text:
                              {"t":"<de-parameterised batch text>","s":[<statement rows>],"o":[<object rows>]}
                              statement row: [statement_no, level, parent_statement_no, "type", start, length, text_start, text_length, context database]
                              object row:    [statement_no, object_no, kind, server, database, schema, object, start, context database]
                           start and length are character positions in @s; text_start and text_length are positions in "t".
                           kind: 1 read, 2 write, 3 execute, 4 ddl. A name part that the Keep options mask in the text is null in the rows.
                           With @Deparameterise = 0, "t" is empty and text_start and text_length are 0.
     @ReturnObjects = 0    the de-parameterised batch text itself (not JSON); with @Deparameterise = 0, @s as it is.
   The body uses only what natively compiled modules accept in SQL Server 2016: no CASE; IF statements throughout. It reads
   the text through a window of 4,000 characters and writes its result through buffers of 4,000 characters, so the cost per
   character does not depend on the length of the batch. SqlBLT.Collect, SqlBLT.load_sessions and the plan parser call it with
   @ReturnObjects = 0 and take the text. */
create function SqlBLT.fnParseSQLJson_Interp (@s nvarchar(max), @KeepDatabaseNames bit, @KeepSchemaNames bit, @KeepObjectNames bit, @ReturnObjects bit = 1, @Deparameterise bit = 1, @ReplaceParamChar nvarchar(32) = N'?') returns nvarchar(max) with schemabinding
as
begin
   if @s is null return null;
   /* what the caller asked for. @rows = 1: the statement rows and the object rows are built and the result is JSON; 0: the result is the
      text alone. @txt = 1: the de-parameterised text is built; 0: no text is written. Work that serves only the part not asked for
      is skipped (see @trk below). @ti zeroes the text positions of the statement rows when no text is written. */
   declare @rows bit = isnull(@ReturnObjects, 1), @txt bit = isnull(@Deparameterise, 1), @ti int = 1;
   if @rows = 0 and @txt = 0 return @s;
   if @txt = 0 set @ti = 0;
   /* @w is a window of 4,000 characters over the text, from character @wo + 1 to character @we. Natively compiled code reads a
      4,000-character variable many times faster than an nvarchar(max) variable, so every read of the text takes the window when
      the characters are in it and the text itself (@t) when they are not; the window follows the scan. */
   declare @l int = len(@s), @b int = 1, @e int, @w nvarchar(4000) = convert(nvarchar(4000), substring(@s, 1, 4000)), @wo int = 0, @we int;
   while @b <= @l and @b <= 4000 and substring(@w, @b, 1) collate Latin1_General_BIN2 <= N' ' set @b += 1;
   while @b > 4000 and @b <= @l and substring(@s, @b, 1) collate Latin1_General_BIN2 <= N' ' set @b += 1;
   set @e = @l;
   declare @tc nvarchar(1), @tgo bit = 1;
   while @tgo = 1 and @e >= @b
   begin
      if @e <= 4000 set @tc = substring(@w, @e, 1); else set @tc = convert(nvarchar(1), substring(@s, @e, 1));
      if @tc collate Latin1_General_BIN2 <= N' ' set @e -= 1; else set @tgo = 0;
   end
   declare @t nvarchar(max); if @e >= @b set @t = substring(@s, @b, @e - @b + 1) + N' '; else set @t = N'' + N' ';   /* sentinel space */
   set @l = @e - @b + 2;
   set @w = convert(nvarchar(4000), substring(@t, 1, 4000)); if @l > 4000 set @we = 4000; else set @we = @l;
   declare @crlf nchar(2) = N'
';   /* the line break inside the literal is CR LF */
   declare @cr nchar(1) = substring(@crlf, 1, 1), @lf nchar(1) = substring(@crlf, 2, 1), @qq nchar(8) = N'''''''''''''''''';
   /* a line feed and a carriage return as they are written to the text, and the characters a JSON escape adds: escaped when the result is JSON */
   declare @elf nvarchar(2) = @lf, @ecr nvarchar(2) = @cr, @ex int = 0;
   if @rows = 1 begin set @elf = N'\n'; set @ecr = N'\r'; set @ex = 1; end
   /* the text that replaces a literal: @rp as it is written (control characters become spaces; " and \ are escaped when the result is JSON),
      @rl its length in the text, @rx the characters the escapes add. NULL or an empty text gives ? */
   declare @rin nvarchar(32) = isnull(@ReplaceParamChar, N'?'), @rp nvarchar(64) = N'', @rl int, @rx int, @ri int = 1, @rc nchar(1);
   if len(@rin + N'.') = 1 set @rin = N'?';
   set @rl = len(@rin + N'.') - 1;
   while @ri <= @rl
   begin
      set @rc = substring(@rin, @ri, 1);
      if @rc collate Latin1_General_BIN2 < N' ' set @rp += N' ';
      else if @rows = 1 and (@rc collate Latin1_General_BIN2 = N'"' or @rc collate Latin1_General_BIN2 = N'\') set @rp += N'\' + @rc;
      else set @rp += @rc;
      set @ri += 1;
   end
   set @rx = len(@rp + N'.') - 1 - @rl;
   declare @out nvarchar(max) = N'', @ob nvarchar(4000) = N'', @ofl int = 0, @seg int = 1, @i int = 0, @j int, @k int, @c nchar(1), @d nchar(1), @done bit, @h1 nvarchar(1), @h2 nvarchar(1), @hs nvarchar(4000), @g1 bit
         , @prevKind int = 0, @prevKw bit = 0, @afterTop bit = 0, @afterSet bit = 0, @keepNext bit = 0, @byList bit = 0, @keep bit, @nextCtx int = 0, @kwSet bit, @kwTop bit, @kwBy bit, @kwOrd bit
         , @pd int = 0, @cn int = 0, @ck1 int = 0, @cd1 int = 0, @ca1 int = 0, @ck2 int = 0, @cd2 int = 0, @ca2 int = 0, @ck3 int = 0, @cd3 int = 0, @ca3 int = 0
         , @inList bit = 0, @listPos int = 0, @listCnt int = 0, @listPure bit = 0, @listDepth int = 0, @listKind int = 0
         , @valMode int = 0, @valEnd int = 0, @valRows int = 0, @rowPure bit = 0, @rowDepth int = 0
         , @ident nvarchar(128), @is int, @ns int, @ne int, @wsStart int, @wsNl bit = 0, @wsCmt bit
         , @depth int = 0, @inVal bit = 0, @pendFrom int = 0, @pendTop int = 0, @pendVal bit = 0, @pendSet bit = 0
         , @r int, @rs int, @q int, @u int, @ub int, @bdepth int, @decide bit, @decDepth int, @decPos int, @decUnit int, @isSql bit, @isName bit
         , @ws int, @wl int, @r2 int, @rb int, @ok bit, @ce int
         , @kDb bit = isnull(@KeepDatabaseNames, 1), @kSch bit = isnull(@KeepSchemaNames, 1), @kObj bit = isnull(@KeepObjectNames, 1), @maskNames bit = 0, @trk bit = 1
         , @namePos int = 0, @fromList bit = 0, @afterIndex bit = 0, @kwAs bit = 0, @kwName bit = 0, @kwFrom bit = 0, @kwUse bit = 0, @isPath bit = 0
         , @seqDone bit, @np int, @ps int, @pe int, @p1s int, @p1e int, @p2s int, @p2e int, @p3s int, @p3e int, @p4s int, @p4e int, @e2 nchar(1), @role int, @pr int, @pm bit, @sysObj bit, @x int, @pw nvarchar(128);
   /* output position: @ol = length of the text as it will be read from the JSON, @xc = characters the JSON escapes add.
      The text is written to the 4,000-character buffer @ob, and the buffer to @out when it is nearly full (@ofl = characters
      in @out); the statement rows and the object rows likewise through @srb and @orb (@srf, @orf = characters written out). */
   declare @ol int = 0, @xc int = 0, @listOl int = 0, @listXc int = 0, @valOl int = 0, @valXc int = 0
         , @sr nvarchar(max) = N'', @srb nvarchar(4000) = N'', @srl int = 0, @srf int = 0, @orr nvarchar(max) = N'', @orb nvarchar(4000) = N'', @orl int = 0, @orf int = 0, @row nvarchar(1500), @rest nvarchar(1400), @pj nvarchar(300), @nm nvarchar(128), @nw nvarchar(16), @kind nvarchar(12)
         , @fin int = 0, @lvl int = 0, @newLit bit = 0, @litFirst int = 0, @wsHit bit = 0, @wsEnd int = 0, @tk int = 0, @ptk int = 0, @sk int = 0, @st int = 0
         , @rq int = 0, @rqSk int = 0, @nsb int = 0, @nob int = 0, @snMax int = 0, @sj int = 0, @je int = 0, @dl bit = 0, @pesc bit = 0, @inSeq bit = 0, @seqEnd int = 0
         , @emit int = 0, @esn int = 0, @kd int = 0, @fp bit = 0, @nk int = 0, @fromPq int = 0
         , @use0 nvarchar(270) = N'null', @use1 nvarchar(270) = N'null'
         , @cteN int = 0, @c1 nvarchar(128), @c2 nvarchar(128), @c3 nvarchar(128), @c4 nvarchar(128), @c5 nvarchar(128), @c6 nvarchar(128), @c7 nvarchar(128), @c8 nvarchar(128)
         , @zi int, @zb bit, @zs nvarchar(1400);
   /* the statement being read at the current level (the batch, or SQL inside a string literal) and at the other level */
   declare @sn int = 0, @ssb int = 0, @sob int = 0, @spar int = 0, @slv int = 0, @le int = 0, @leo int = 0, @onn int = 0, @hdr int = 0, @ddl int = 0, @cdp int = 0, @sc int = 0, @pq int = 0, @bgPos int = 0, @bgOut int = 0, @nmc int = 0, @ske int = 0, @x_nmc int = 0, @x_ske int = 0
         , @fIns bit = 0, @fUpd bit = 0, @fCte bit = 0, @cteExp bit = 0, @gr bit = 0, @aliasExp bit = 0
         , @sty nvarchar(40) = N'', @sdb nvarchar(270) = N'null', @tgt nvarchar(128), @tgtRest nvarchar(1400), @lastRest nvarchar(1400)
         , @x_sn int = 0, @x_ssb int = 0, @x_sob int = 0, @x_spar int = 0, @x_slv int = 0, @x_le int = 0, @x_leo int = 0, @x_onn int = 0, @x_hdr int = 0, @x_ddl int = 0, @x_cdp int = 0, @x_sc int = 0, @x_pq int = 0, @x_bgPos int = 0, @x_bgOut int = 0
         , @x_fIns bit = 0, @x_fUpd bit = 0, @x_fCte bit = 0, @x_cteExp bit = 0, @x_gr bit = 0, @x_aliasExp bit = 0
         , @x_namePos int = 0, @x_nk int = 0, @x_fromPq int = 0, @x_fromList bit = 0, @x_afterIndex bit = 0, @partPos int = 0, @aliasOK bit = 0
         , @x_sty nvarchar(40) = N'', @x_sdb nvarchar(270) = N'null', @x_tgt nvarchar(128), @x_tgtRest nvarchar(1400), @x_lastRest nvarchar(1400);
   if @kDb = 0 or @kSch = 0 or @kObj = 0 set @maskNames = 1;
   /* @trk = 0: no statement and no name is tracked. That is the case when no rows are returned and no name is masked: the text needs
      neither. Masking a name needs to know which words are names, so it keeps the tracking and only the rows are left out. */
   if @rows = 0 and @maskNames = 0 set @trk = 0;
   while @fin < 2
   begin
      /* the window follows the scan and keeps the text that is still to be copied: after this it holds at least 150 characters
         before the scan position and 600 after it, or it reaches the start or the end of the text. The output buffer is written
         out when it is nearly full. */
      if (@we < @l and @we - @i < 600) or (@wo > 0 and @i - @wo < 150)
      begin
         set @wo = @i - 1000; if @seg - 1 < @wo and @i - @seg < 2400 set @wo = @seg - 1; if @wo < 0 set @wo = 0;
         set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l;
      end
      if @ol + @xc - @ofl > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end
      /* the level changed with the last token: the statement state of the two levels changes places */
      if @trk = 1 and ((@depth > 0 and @lvl = 0) or (@depth = 0 and @lvl = 1))
      begin
         set @zi = @sn; set @sn = @x_sn; set @x_sn = @zi; set @zi = @ssb; set @ssb = @x_ssb; set @x_ssb = @zi; set @zi = @sob; set @sob = @x_sob; set @x_sob = @zi;
         set @zi = @spar; set @spar = @x_spar; set @x_spar = @zi; set @zi = @slv; set @slv = @x_slv; set @x_slv = @zi; set @zi = @le; set @le = @x_le; set @x_le = @zi;
         set @zi = @leo; set @leo = @x_leo; set @x_leo = @zi; set @zi = @onn; set @onn = @x_onn; set @x_onn = @zi; set @zi = @hdr; set @hdr = @x_hdr; set @x_hdr = @zi;
         set @zi = @ddl; set @ddl = @x_ddl; set @x_ddl = @zi; set @zi = @cdp; set @cdp = @x_cdp; set @x_cdp = @zi; set @zi = @sc; set @sc = @x_sc; set @x_sc = @zi;
         set @zi = @pq; set @pq = @x_pq; set @x_pq = @zi; set @zi = @bgPos; set @bgPos = @x_bgPos; set @x_bgPos = @zi; set @zi = @bgOut; set @bgOut = @x_bgOut; set @x_bgOut = @zi;
         set @zi = @nmc; set @nmc = @x_nmc; set @x_nmc = @zi; set @zi = @ske; set @ske = @x_ske; set @x_ske = @zi;
         set @zi = @namePos; set @namePos = @x_namePos; set @x_namePos = @zi; set @zi = @nk; set @nk = @x_nk; set @x_nk = @zi; set @zi = @fromPq; set @fromPq = @x_fromPq; set @x_fromPq = @zi;
         set @zb = @fromList; set @fromList = @x_fromList; set @x_fromList = @zb; set @zb = @afterIndex; set @afterIndex = @x_afterIndex; set @x_afterIndex = @zb;
         set @zb = @fIns; set @fIns = @x_fIns; set @x_fIns = @zb; set @zb = @fUpd; set @fUpd = @x_fUpd; set @x_fUpd = @zb; set @zb = @fCte; set @fCte = @x_fCte; set @x_fCte = @zb;
         set @zb = @cteExp; set @cteExp = @x_cteExp; set @x_cteExp = @zb; set @zb = @gr; set @gr = @x_gr; set @x_gr = @zb; set @zb = @aliasExp; set @aliasExp = @x_aliasExp; set @x_aliasExp = @zb;
         set @zs = @sty; set @sty = @x_sty; set @x_sty = @zs; set @zs = @sdb; set @sdb = @x_sdb; set @x_sdb = @zs; set @zs = @tgt; set @tgt = @x_tgt; set @x_tgt = @zs;
         set @zs = @tgtRest; set @tgtRest = @x_tgtRest; set @x_tgtRest = @zs; set @zs = @lastRest; set @lastRest = @x_lastRest; set @x_lastRest = @zs;
         set @ptk = 0;
         if @lvl = 0
         begin
            set @lvl = 1;
            if @newLit = 1 begin set @newLit = 0; set @pq = 0; set @use1 = N'null'; set @namePos = 0; set @fromList = 0; set @afterIndex = 0; if @sn > 0 set @rq = 1; end   /* a new literal: the statement of an earlier literal ends */
            else begin if @namePos = 1
            begin                                                                                /* the literal continues after a name built outside it */
               if @i + 1 > @wo and @i + 1 <= @we set @d = substring(@w, @i + 1 - @wo, 1); else if @i + 1 >= 1 and @i + 1 <= @l set @d = convert(nvarchar(1), substring(@t, @i + 1, 1)); else set @d = N'';
               if @d collate Latin1_General_BIN2 <= N' ' begin set @namePos = 0; set @aliasOK = 1; end   /* that name is complete: an alias may follow */
               else if @d <> N'.' set @partPos = @i + 1;                                               /* the end of that name: no object */
            end end
         end
         else begin set @lvl = 0; set @le = @i; set @leo = @ol + @i + 1 - @seg; end                                  /* the literal is a token of the outer statement */
      end
      /* a statement ends (1), and the next one starts at the keyword read last (2) */
      if @trk = 1 and @rq > 0
      begin
         /* text in a string literal that only looks like a statement gives no row: a keyword alone, or a statement that needs an object and names none */
         if @x_sn > 0 and (@lvl = 0 or @fin = 1)
         begin
            if @x_slv > 0 and (@x_le <= @x_ske or (@x_sc in (2, 3, 4, 5, 15, 16, 17, 18, 43) and @x_nmc = 0)) begin if @x_sn = @snMax set @snMax -= 1; set @x_sn = 0; end
            else
            begin
               if @x_tgt is not null
               begin
                  set @x_onn += 1; if @rows = 1 begin set @row = N'[' + convert(nvarchar(11), @x_sn) + N',' + convert(nvarchar(11), @x_onn) + N',2,' + @x_tgtRest;
                  if @orl - @orf + len(@row) > 3900 begin set @orr += @orb; set @orb = N''; set @orf = @orl; end if @orl > 0 set @orb += N','; set @orb += @row; set @orl += len(@row) + 1; end
               end
               if @rows = 1 begin set @row = N'[' + convert(nvarchar(11), @x_sn) + N',' + convert(nvarchar(11), @x_slv) + N',' + convert(nvarchar(11), @x_spar) + N',"' + @x_sty + N'",' + convert(nvarchar(11), @x_ssb + @b - 1) + N',' + convert(nvarchar(11), @x_le - @x_ssb + 1)
                        + N',' + convert(nvarchar(11), (@x_sob + 1) * @ti) + N',' + convert(nvarchar(11), (@x_leo - @x_sob) * @ti) + N',' + @x_sdb + N']';
               if @srl - @srf + len(@row) > 3900 begin set @sr += @srb; set @srb = N''; set @srf = @srl; end if @srl > 0 set @srb += N','; set @srb += @row; set @srl += len(@row) + 1; end set @x_sn = 0;
            end
            set @x_fIns = 0; set @x_fUpd = 0; set @x_fCte = 0; set @x_cteExp = 0; set @x_hdr = 0; set @x_gr = 0; set @x_ddl = 0; set @x_cdp = 0; set @x_sc = 0; set @x_aliasExp = 0; set @x_tgt = null; set @x_nmc = 0;
         end
         if @sn > 0
         begin
            if @slv > 0 and (@le <= @ske or (@sc in (2, 3, 4, 5, 15, 16, 17, 18, 43) and @nmc = 0)) begin if @sn = @snMax set @snMax -= 1; set @sn = 0; end
            else
            begin
               if @tgt is not null
               begin
                  set @onn += 1; if @rows = 1 begin set @row = N'[' + convert(nvarchar(11), @sn) + N',' + convert(nvarchar(11), @onn) + N',2,' + @tgtRest;
                  if @orl - @orf + len(@row) > 3900 begin set @orr += @orb; set @orb = N''; set @orf = @orl; end if @orl > 0 set @orb += N','; set @orb += @row; set @orl += len(@row) + 1; end
               end
               if @rows = 1 begin set @row = N'[' + convert(nvarchar(11), @sn) + N',' + convert(nvarchar(11), @slv) + N',' + convert(nvarchar(11), @spar) + N',"' + @sty + N'",' + convert(nvarchar(11), @ssb + @b - 1) + N',' + convert(nvarchar(11), @le - @ssb + 1)
                        + N',' + convert(nvarchar(11), (@sob + 1) * @ti) + N',' + convert(nvarchar(11), (@leo - @sob) * @ti) + N',' + @sdb + N']';
               if @srl - @srf + len(@row) > 3900 begin set @sr += @srb; set @srb = N''; set @srf = @srl; end if @srl > 0 set @srb += N','; set @srb += @row; set @srl += len(@row) + 1; end set @sn = 0;
            end
         end
         set @nmc = 0;
         set @fIns = 0; set @fUpd = 0; set @fCte = 0; set @cteExp = 0; set @hdr = 0; set @gr = 0; set @ddl = 0; set @cdp = 0; set @sc = 0; set @aliasExp = 0; set @tgt = null;
         if @lvl = 0 set @cteN = 0;
         if @rq = 2
         begin
            set @snMax += 1; set @sn = @snMax; set @sc = @rqSk; set @ssb = @nsb; set @sob = @nob; set @slv = @depth; set @onn = 0;
            if @lvl = 1 begin set @spar = @x_sn; if @use1 <> N'null' set @sdb = @use1; else set @sdb = @use0; end else begin set @spar = 0; set @sdb = @use0; end
            if @rqSk = 1 set @sty = N'SELECT';
            else if @rqSk = 2 set @sty = N'INSERT';
            else if @rqSk = 3 set @sty = N'UPDATE';
            else if @rqSk = 4 set @sty = N'DELETE';
            else if @rqSk = 5 set @sty = N'MERGE';
            else if @rqSk = 6 set @sty = N'EXECUTE';
            else if @rqSk = 7 set @sty = N'WITH';
            else if @rqSk = 8 set @sty = N'SET';
            else if @rqSk = 9 set @sty = N'DECLARE';
            else if @rqSk = 10 set @sty = N'IF';
            else if @rqSk = 11 set @sty = N'WHILE';
            else if @rqSk = 15 set @sty = N'CREATE';
            else if @rqSk = 16 set @sty = N'ALTER';
            else if @rqSk = 17 set @sty = N'DROP';
            else if @rqSk = 18 set @sty = N'TRUNCATE TABLE';
            else if @rqSk = 19 set @sty = N'RETURN';
            else if @rqSk = 20 set @sty = N'PRINT';
            else if @rqSk = 21 set @sty = N'RAISERROR';
            else if @rqSk = 22 set @sty = N'THROW';
            else if @rqSk = 23 set @sty = N'COMMIT';
            else if @rqSk = 24 set @sty = N'ROLLBACK';
            else if @rqSk = 25 set @sty = N'SAVE TRANSACTION';
            else if @rqSk = 26 set @sty = N'USE';
            else if @rqSk = 27 set @sty = N'GOTO';
            else if @rqSk = 28 set @sty = N'BREAK';
            else if @rqSk = 29 set @sty = N'CONTINUE';
            else if @rqSk = 30 set @sty = N'WAITFOR';
            else if @rqSk = 31 set @sty = N'GRANT';
            else if @rqSk = 32 set @sty = N'DENY';
            else if @rqSk = 33 set @sty = N'REVOKE';
            else if @rqSk = 34 set @sty = N'OPEN';
            else if @rqSk = 35 set @sty = N'CLOSE';
            else if @rqSk = 36 set @sty = N'FETCH';
            else if @rqSk = 37 set @sty = N'DEALLOCATE';
            else if @rqSk = 38 set @sty = N'DBCC';
            else if @rqSk = 39 set @sty = N'BACKUP';
            else if @rqSk = 40 set @sty = N'RESTORE';
            else if @rqSk = 41 set @sty = N'CHECKPOINT';
            else if @rqSk = 42 set @sty = N'KILL';
            else if @rqSk = 43 set @sty = N'BULK INSERT';
            else if @rqSk = 45 set @sty = N'REVERT';
            else if @rqSk = 49 set @sty = N'BEGIN TRANSACTION';
            else if @rqSk = 50 set @sty = N'RECONFIGURE';
            else if @rqSk = 51 set @sty = N'SHUTDOWN';
            else set @sty = N'UNKNOWN';
            if @rqSk = 2 set @fIns = 1; else if @rqSk = 3 set @fUpd = 1; else if @rqSk = 7 begin set @fCte = 1; set @cteExp = 1; end
            else if @rqSk in (15, 16, 17) set @ddl = 1; else if @rqSk in (31, 32, 33) set @gr = 1;
            set @le = @i; set @leo = @ol + @i + 1 - @seg; set @ske = @i;
         end
         set @rq = 0;
      end
      if @i < @l
      begin
      set @i += 1; set @c = substring(@w, @i - @wo, 1); set @d = substring(@w, @i + 1 - @wo, 1);   /* always in the window, or past the end of the text: see the top of the loop */
      if @c = N''''                                                                              /* a quote run, at any depth */
      begin
         set @rs = @i; set @r = 1;
         set @g1 = 1;
         while @g1 = 1
         begin
            if @rs + @r > @wo and @rs + @r <= @we set @h1 = substring(@w, @rs + @r - @wo, 1); else if @rs + @r >= 1 and @rs + @r <= @l set @h1 = convert(nvarchar(1), substring(@t, @rs + @r, 1)); else set @h1 = N'';
            if @h1 = N'''' set @r += 1; else set @g1 = 0;
         end
         if @depth > 0 and @inVal = 0 and @namePos = 1 and @prevKind = 1 and @prevKw = 1 set @nmc += 1;   /* a name built outside the literal */
         if @txt = 1 begin if @inVal = 0 and @rs > @seg begin begin if @ol + @xc - @ofl + @rs - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @rs - @seg > 3800 begin set @out += substring(@t, @seg, @rs - @seg); set @ofl += @rs - @seg; end else if @seg > @wo and @seg + @rs - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @rs - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @rs - @seg)); set @ol += @rs - @seg; end end end
         set @i = @rs + @r - 1; set @seg = @i + 1; set @q = @rs; set @pendSet = 0; set @decide = 0;
         while @r > 0 or @decide = 1
         begin
            if @ol + @xc - @ofl > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end
            if @decide = 1                                                                       /* a literal opens at depth @decDepth: continue a chain, copy a name, parse SQL, or skip a value */
            begin
               set @decide = 0; set @isSql = 0; set @isName = 0; set @ok = 0;
               if @pendFrom = @decDepth                                                          /* chain continuation: + or += before the delimiter (whitespace, N prefix allowed) */
               begin
                  set @j = @rs - 1;
                  if @j >= 1 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                  if @j >= 1 and (@h1 collate Latin1_General_BIN2 = N'N' or @h1 collate Latin1_General_BIN2 = N'n') set @j -= 1;
                  set @g1 = 1;
                  while @g1 = 1
                  begin
                     if @j >= 1 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                     if @j >= 1 and @h1 collate Latin1_General_BIN2 <= N' ' set @j -= 1; else set @g1 = 0;
                  end
                  if @j >= 1 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                  if @j >= 1 and @h1 = N'+' set @ok = 1;
                  else begin
                     if @j >= 2 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                     if @j >= 2 and @h1 = N'=' begin if @j - 1 > @wo and @j - 1 <= @we set @h2 = substring(@w, @j - 1 - @wo, 1); else if @j - 1 >= 1 and @j - 1 <= @l set @h2 = convert(nvarchar(1), substring(@t, @j - 1, 1)); else set @h2 = N''; end
                     if @j >= 2 and @h1 = N'=' and @h2 = N'+' set @ok = 1;
                  end
               end
               set @pendFrom = 0;
               if @ok = 1 begin set @depth = @pendTop; set @inVal = @pendVal; end
               else
               begin
                   /* an XQuery path: the first argument of an xml method is kept whole */
                   set @isPath = 0; set @j = @rs - 1;
                   if @j >= 1 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                   if @j >= 1 and (@h1 collate Latin1_General_BIN2 = N'N' or @h1 collate Latin1_General_BIN2 = N'n') set @j -= 1;
                   set @g1 = 1;
                   while @g1 = 1
                   begin
                      if @j >= 1 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                      if @j >= 1 and @h1 collate Latin1_General_BIN2 <= N' ' set @j -= 1; else set @g1 = 0;
                   end
                   if @j >= 1 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                   if @j >= 1 and @h1 = N'('
                   begin
                      set @j -= 1;
                      set @g1 = 1;
                      while @g1 = 1
                      begin
                         if @j >= 1 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                         if @j >= 1 and @h1 collate Latin1_General_BIN2 <= N' ' set @j -= 1; else set @g1 = 0;
                      end
                      set @k = @j;
                      set @g1 = 1;
                      while @g1 = 1
                      begin
                         if @k >= 1 begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                         if @k >= 1 and (@h1 collate Latin1_General_BIN2 between N'a' and N'z' or @h1 collate Latin1_General_BIN2 between N'A' and N'Z') set @k -= 1; else set @g1 = 0;
                      end
                      if @j - @k between 5 and 6 and @k >= 1 begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                      if @j - @k between 5 and 6 and @k >= 1 and @h1 = N'.' begin if @j - @k > 0 begin if @k + 1 > @wo and @k + 1 + @j - @k - 1 <= @we set @hs = substring(@w, @k + 1 - @wo, @j - @k); else set @hs = convert(nvarchar(4000), substring(@t, @k + 1, @j - @k)); end else set @hs = N''; end
                      if @j - @k between 5 and 6 and @k >= 1 and @h1 = N'.' and @hs collate Latin1_General_CI_AS in (N'value', N'query', N'exist', N'nodes', N'modify')
                      begin
                         set @j = @decPos; set @ok = 0;
                         while @j <= @l and @ok = 0
                         begin
                            if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                            if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                            if @h1 = N''''
                            begin
                               set @r2 = 1;
                               set @g1 = 1;
                               while @g1 = 1
                               begin
                                  if @j + @r2 > @wo and @j + @r2 <= @we set @h1 = substring(@w, @j + @r2 - @wo, 1); else if @j + @r2 >= 1 and @j + @r2 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + @r2, 1)); else set @h1 = N'';
                                  if @h1 = N'''' set @r2 += 1; else set @g1 = 0;
                               end
                               if @r2 >= 2 * @decUnit and @r2 % (2 * @decUnit) = 0 set @j += @r2;
                               else if @r2 >= @decUnit begin set @j += (@r2 / (2 * @decUnit)) * (2 * @decUnit); set @r2 = @r2 % (2 * @decUnit); set @ok = 1; end
                               else set @j += @r2;
                            end
                            else set @j += 1;
                         end
                         if @ok = 1 begin set @isName = 1; set @isPath = 1; end
                      end
                   end
                   /* a dotted object name: identifier characters, brackets and dots only, at least one dot, closed by this literal's delimiter */
                   if @isPath = 1 set @j = @j; else set @j = @decPos; 
                   if @j > @wo and @j <= @we set @d = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @d = convert(nvarchar(1), substring(@t, @j, 1)); else set @d = N'';
                   set @k = 0;
                   if @isPath = 0
                  begin if @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d = N'_' or @d = N'#' or @d = N'[' or @d collate Latin1_General_BIN2 > N'~'
                  begin
                     set @done = 0;
                     while @done = 0
                     begin
                        if @j > @wo and @j <= @we set @d = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @d = convert(nvarchar(1), substring(@t, @j, 1)); else set @d = N'';
                        if @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d collate Latin1_General_BIN2 between N'0' and N'9'
                           or @d = N'_' or @d = N'#' or @d = N'$' or @d = N'[' or @d = N']' or @d collate Latin1_General_BIN2 > N'~' set @j += 1;
                        else if @d = N'.' begin set @k += 1; set @j += 1; end
                        else set @done = 1;
                        if @j - @decPos > 400 set @done = 1;
                     end
                     if @k >= 1 and @j - @decPos <= 400 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                     if @k >= 1 and @j - @decPos <= 400 and @h1 = N'''' begin if @j - 1 > @wo and @j - 1 <= @we set @h2 = substring(@w, @j - 1 - @wo, 1); else if @j - 1 >= 1 and @j - 1 <= @l set @h2 = convert(nvarchar(1), substring(@t, @j - 1, 1)); else set @h2 = N''; end
                     if @k >= 1 and @j - @decPos <= 400 and @h1 = N'''' and @h2 <> N'.'
                     begin
                        set @r2 = 1;
                        set @g1 = 1;
                        while @g1 = 1
                        begin
                           if @j + @r2 > @wo and @j + @r2 <= @we set @h1 = substring(@w, @j + @r2 - @wo, 1); else if @j + @r2 >= 1 and @j + @r2 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + @r2, 1)); else set @h1 = N'';
                           if @h1 = N'''' set @r2 += 1; else set @g1 = 0;
                        end
                        if @r2 >= @decUnit and @r2 < 2 * @decUnit set @isName = 1;
                     end
                  end end
                  if @isName = 1                                                                 /* copied with its closing delimiter; the rest of that run continues here */
                  begin
                     set @ce = @j + @decUnit - 1;
                     if @isPath = 1
                     begin                                                                           /* the path is copied with the JSON escapes */
                        set @x = @q;
                        while @txt = 1 and @x <= @ce
                        begin
                           if @ol + @xc - @ofl > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @x >= @we and @we < @l begin set @wo = @x - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                           if @x > @wo and @x <= @we set @d = substring(@w, @x - @wo, 1); else if @x >= 1 and @x <= @l set @d = convert(nvarchar(1), substring(@t, @x, 1)); else set @d = N'';
                           if @txt = 1 begin if @rows = 1 and (@d collate Latin1_General_BIN2 = N'"' or @d collate Latin1_General_BIN2 = N'\') begin set @ob += N'\' + @d; set @xc += 1; end
                           else if @d collate Latin1_General_BIN2 < N' '
                           begin
                              if @d collate Latin1_General_BIN2 = @lf begin set @ob += @elf; set @xc += @ex; end
                              else if @d collate Latin1_General_BIN2 = @cr begin set @ob += @ecr; set @xc += @ex; end
                              else set @ob += N' ';
                           end
                           else set @ob += @d;
                           set @ol += 1; end set @x += 1;
                        end
                     end
                     else begin if @maskNames = 0 begin if @txt = 1 begin begin if @ol + @xc - @ofl + @ce - @q + 1 > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @ce - @q + 1 > 3800 begin set @out += substring(@t, @q, @ce - @q + 1); set @ofl += @ce - @q + 1; end else if @q > @wo and @q + @ce - @q + 1 - 1 <= @we set @ob += substring(@w, @q - @wo, @ce - @q + 1); else set @ob += convert(nvarchar(4000), substring(@t, @q, @ce - @q + 1)); set @ol += @ce - @q + 1; end end end
                     else
                     begin                                                                           /* parts by position: object, schema.object, database.schema.object, server.database.schema.object */
                        if @txt = 1 begin if @ol + @xc - @ofl + @decPos - @q > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @decPos - @q > 3800 begin set @out += substring(@t, @q, @decPos - @q); set @ofl += @decPos - @q; end else if @q > @wo and @q + @decPos - @q - 1 <= @we set @ob += substring(@w, @q - @wo, @decPos - @q); else set @ob += convert(nvarchar(4000), substring(@t, @q, @decPos - @q)); set @ol += @decPos - @q; end set @x = @decPos; set @np = 0;
                        while @x < @j and @np < 4
                        begin
                           set @ps = @x; 
                           if @x > @wo and @x <= @we set @d = substring(@w, @x - @wo, 1); else if @x >= 1 and @x <= @l set @d = convert(nvarchar(1), substring(@t, @x, 1)); else set @d = N'';
                           if @d = N'[' begin 
                           set @g1 = 1;
                           while @g1 = 1
                           begin
                              if @x < @j begin if @x > @wo and @x <= @we set @h1 = substring(@w, @x - @wo, 1); else if @x >= 1 and @x <= @l set @h1 = convert(nvarchar(1), substring(@t, @x, 1)); else set @h1 = N''; end
                              if @x < @j and @h1 <> N']' set @x += 1; else set @g1 = 0;
                           end
                           set @x += 1; end
                           else begin
                              set @g1 = 1;
                              while @g1 = 1
                              begin
                                 if @x < @j begin if @x > @wo and @x <= @we set @h1 = substring(@w, @x - @wo, 1); else if @x >= 1 and @x <= @l set @h1 = convert(nvarchar(1), substring(@t, @x, 1)); else set @h1 = N''; end
                                 if @x < @j and @h1 <> N'.' set @x += 1; else set @g1 = 0;
                              end
                           end
                           set @pe = @x - 1; set @np += 1;
                           if @np = 1 begin set @p1s = @ps; set @p1e = @pe; end else if @np = 2 begin set @p2s = @ps; set @p2e = @pe; end else if @np = 3 begin set @p3s = @ps; set @p3e = @pe; end else begin set @p4s = @ps; set @p4e = @pe; end
                           if @x > @wo and @x <= @we set @h1 = substring(@w, @x - @wo, 1); else if @x >= 1 and @x <= @l set @h1 = convert(nvarchar(1), substring(@t, @x, 1)); else set @h1 = N'';
                           if @h1 = N'.' set @x += 1;
                        end
                        set @sysObj = 0;
                        if @np >= 2 begin if @np = 2 set @ps = @p1s; else if @np = 3 set @ps = @p2s; else set @ps = @p3s; if @np = 2 set @pe = @p1e; else if @np = 3 set @pe = @p2e; else set @pe = @p3e; 
                        if @pe >= @ps begin if @pe - @ps + 1 > 0 begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @hs = substring(@w, @ps - @wo, @pe - @ps + 1); else set @hs = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end else set @hs = N''; end
                        if @pe >= @ps and @hs collate Latin1_General_CI_AS in (N'sys', N'[sys]', N'INFORMATION_SCHEMA', N'[INFORMATION_SCHEMA]') set @sysObj = 1; end
                        if @np >= 3 begin if @np = 3 set @ps = @p1s; else set @ps = @p2s; if @np = 3 set @pe = @p1e; else set @pe = @p2e; 
                        if @pe >= @ps begin if @pe - @ps + 1 > 0 begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @hs = substring(@w, @ps - @wo, @pe - @ps + 1); else set @hs = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end else set @hs = N''; end
                        if @pe >= @ps and @hs collate Latin1_General_CI_AS in (N'master', N'msdb', N'model', N'[master]', N'[msdb]', N'[model]') set @sysObj = 1; end
                        set @x = 1;
                        while @x <= @np
                        begin
                           if @x = 1 set @ps = @p1s; else if @x = 2 set @ps = @p2s; else if @x = 3 set @ps = @p3s; else set @ps = @p4s; if @x = 1 set @pe = @p1e; else if @x = 2 set @pe = @p2e; else if @x = 3 set @pe = @p3e; else set @pe = @p4e;
                           if @np - @x = 0 set @pr = 3; else if @np - @x = 1 set @pr = 2; else if @np - @x = 2 set @pr = 1; else set @pr = 5;                                         /* 3 object, 2 schema, 1 database, 5 server */
                           if @pe >= @ps begin if @pe - @ps + 1 > 128 begin if @ps > @wo and @ps + 128 - 1 <= @we set @pw = substring(@w, @ps - @wo, 128); else set @pw = convert(nvarchar(4000), substring(@t, @ps, 128)); end else begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @pw = substring(@w, @ps - @wo, @pe - @ps + 1); else set @pw = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end end else set @pw = N'';
                           if @pe < @ps set @pm = 0;
                           else if substring(@pw, 1, 1) = N'$' set @pm = 0;
                           else if @pr = 1 and @kDb = 0 and @pw collate Latin1_General_CI_AS not in (N'master', N'tempdb', N'msdb', N'model', N'[master]', N'[tempdb]', N'[msdb]', N'[model]') set @pm = 1;
                           else if @pr = 2 and @kSch = 0 and @pw collate Latin1_General_CI_AS not in (N'dbo', N'sys', N'INFORMATION_SCHEMA', N'[dbo]', N'[sys]', N'[INFORMATION_SCHEMA]') set @pm = 1;
                           else if @pr = 3 and @kObj = 0 and @sysObj = 0 and substring(@pw, 1, 3) collate Latin1_General_CI_AS not in (N'sp_', N'xp_') and substring(@pw, 1, 4) collate Latin1_General_CI_AS not in (N'[sp_', N'[xp_') set @pm = 1;
                           else set @pm = 0;
                           if @txt = 1 begin if @pm = 1 begin if substring(@pw, 1, 1) = N'[' begin set @ob += N'[?]'; set @ol += 3; end else begin set @ob += N'?'; set @ol += 1; end end
                           else if @pe >= @ps begin begin if @ol + @xc - @ofl + @pe - @ps + 1 > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @pe - @ps + 1 > 3800 begin set @out += substring(@t, @ps, @pe - @ps + 1); set @ofl += @pe - @ps + 1; end else if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @ob += substring(@w, @ps - @wo, @pe - @ps + 1); else set @ob += convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); set @ol += @pe - @ps + 1; end end
                           if @x < @np begin set @ob += N'.'; set @ol += 1; end end
                           set @x += 1;
                        end
                        if @txt = 1 begin if @ol + @xc - @ofl + @decUnit > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @decUnit > 3800 begin set @out += substring(@t, @j, @decUnit); set @ofl += @decUnit; end else if @j > @wo and @j + @decUnit - 1 <= @we set @ob += substring(@w, @j - @wo, @decUnit); else set @ob += convert(nvarchar(4000), substring(@t, @j, @decUnit)); set @ol += @decUnit; end
                     end end
                     set @r = @r2 - @decUnit; set @rs = @j; set @q = @ce + 1;
                     set @i = @j + @r2 - 1; set @seg = @i + 1;
                     set @prevKind = 1; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @byList = 0; set @nextCtx = 0;
                     if @inList = 1 set @listPure = 0;
                     if @valMode = 2 set @rowPure = 0; else if @valMode in (1, 3) set @valMode = 0;
                  end
                  else
                  begin
                     /* a parameter definition: @name followed by whitespace */
                     set @j = @decPos;
                     set @g1 = 1;
                     while @g1 = 1
                     begin
                        if @j <= @l begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                        if @j <= @l and @h1 collate Latin1_General_BIN2 <= N' ' begin set @j += 1; if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
                     end
                     if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                     if @h1 = N'@'
                     begin
                        set @k = @j + 1; set @done = 0;
                        while @done = 0
                        begin
                           if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N'';
                           if @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d collate Latin1_General_BIN2 between N'0' and N'9'
                              or @d = N'_' or @d = N'@' or @d = N'#' or @d = N'$' or @d collate Latin1_General_BIN2 > N'~' set @k += 1;
                           else set @done = 1;
                        end
                        if @k > @j + 1 and @d collate Latin1_General_BIN2 <= N' ' set @isSql = 1;
                     end
                     /* a statement keyword as a whole word; comments and escaped quotes skipped; the scan goes on across a chain break */
                     set @j = @decPos; set @ws = 0;
                     while @j <= @l and @isSql = 0
                     begin
                        if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                        if @j > @wo and @j <= @we set @d = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @d = convert(nvarchar(1), substring(@t, @j, 1)); else set @d = N'';
                        if @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d collate Latin1_General_BIN2 between N'0' and N'9'
                           or @d = N'_' or @d = N'@' or @d = N'#' or @d = N'$' or @d collate Latin1_General_BIN2 > N'~'
                        begin
                           if @ws = 0 set @ws = @j;
                           set @j += 1;
                        end
                        else
                        begin
                           if @ws > 0
                           begin
                              set @wl = @j - @ws;
                              if @wl between 3 and 9 begin if @wl > 0 begin if @ws > @wo and @ws + @wl - 1 <= @we set @hs = substring(@w, @ws - @wo, @wl); else set @hs = convert(nvarchar(4000), substring(@t, @ws, @wl)); end else set @hs = N''; end
                              if @wl between 3 and 9 and @hs collate Latin1_General_CI_AS in (N'select', N'insert', N'update', N'delete', N'merge', N'exec', N'execute', N'declare', N'create', N'alter', N'drop', N'truncate', N'grant', N'revoke', N'deny', N'backup', N'restore', N'dbcc', N'waitfor', N'raiserror', N'bulk', N'use') set @isSql = 1;
                              set @ws = 0;
                           end
                           if @d = N'-' begin if @j + 1 > @wo and @j + 1 <= @we set @h1 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h1 = N''; end
                           if @d = N'-' and @h1 = N'-'
                           begin
                              set @j += 2;
                              set @g1 = 1;
                              while @g1 = 1
                              begin
                                 if @j <= @l begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                                 if @j <= @l and @h1 collate Latin1_General_BIN2 <> @cr and @h1 collate Latin1_General_BIN2 <> @lf begin set @j += 1; if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
                              end
                           end
                           else begin
                              if @d = N'/' begin if @j + 1 > @wo and @j + 1 <= @we set @h1 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h1 = N''; end
                              if @d = N'/' and @h1 = N'*'
                              begin
                                 set @j += 2; set @k = 1;
                                 while @j <= @l and @k > 0
                                 begin
                                    if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                                    if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                                    if @h1 = N'/' begin if @j + 1 > @wo and @j + 1 <= @we set @h2 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h2 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h2 = N''; end
                                    if @h1 = N'/' and @h2 = N'*' begin set @k += 1; set @j += 2; end
                                    else begin
                                       if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                                       if @h1 = N'*' begin if @j + 1 > @wo and @j + 1 <= @we set @h2 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h2 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h2 = N''; end
                                       if @h1 = N'*' and @h2 = N'/' begin set @k -= 1; set @j += 2; end
                                       else set @j += 1;
                                    end
                                 end
                              end
                              else begin if @d = N''''
                              begin
                                 set @r2 = 1;
                                 set @g1 = 1;
                                 while @g1 = 1
                                 begin
                                    if @j + @r2 > @wo and @j + @r2 <= @we set @h1 = substring(@w, @j + @r2 - @wo, 1); else if @j + @r2 >= 1 and @j + @r2 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + @r2, 1)); else set @h1 = N'';
                                    if @h1 = N'''' set @r2 += 1; else set @g1 = 0;
                                 end
                                 if @r2 >= 2 * @decUnit set @j += (@r2 / (2 * @decUnit)) * (2 * @decUnit);
                                 else begin if @r2 >= @decUnit set @j = @l + 1;
                                 else
                                 begin
                                    set @rb = @r2; set @j += @r2;
                                    set @g1 = 1;
                                    while @g1 = 1
                                    begin
                                       if @j <= @l begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                                       if @j <= @l and @h1 <> N'''' begin set @j += 1; if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
                                    end
                                    set @ok = 0;
                                    if @j <= @l
                                    begin
                                       set @r2 = 1;
                                       set @g1 = 1;
                                       while @g1 = 1
                                       begin
                                          if @j + @r2 > @wo and @j + @r2 <= @we set @h1 = substring(@w, @j + @r2 - @wo, 1); else if @j + @r2 >= 1 and @j + @r2 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + @r2, 1)); else set @h1 = N'';
                                          if @h1 = N'''' set @r2 += 1; else set @g1 = 0;
                                       end
                                       set @k = @j - 1;
                                       if @k >= 1 begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                                       if @k >= 1 and (@h1 collate Latin1_General_BIN2 = N'N' or @h1 collate Latin1_General_BIN2 = N'n') set @k -= 1;
                                       set @g1 = 1;
                                       while @g1 = 1
                                       begin
                                          if @k >= 1 begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                                          if @k >= 1 and @h1 collate Latin1_General_BIN2 <= N' ' set @k -= 1; else set @g1 = 0;
                                       end
                                       if @k >= 1 begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                                       if @k >= 1 and @h1 = N'+' set @ok = 1;
                                       else begin
                                          if @k >= 2 begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                                          if @k >= 2 and @h1 = N'=' begin if @k - 1 > @wo and @k - 1 <= @we set @h2 = substring(@w, @k - 1 - @wo, 1); else if @k - 1 >= 1 and @k - 1 <= @l set @h2 = convert(nvarchar(1), substring(@t, @k - 1, 1)); else set @h2 = N''; end
                                          if @k >= 2 and @h1 = N'=' and @h2 = N'+' set @ok = 1;
                                       end
                                    end
                                    if @ok = 1 and @r2 >= @rb set @j += @rb; else set @j = @l + 1;
                                 end end
                              end
                              else set @j += 1; end
                           end
                        end
                     end
                     if @isSql = 1 begin set @depth += 1; set @litFirst = 2; if @decDepth = 1 set @newLit = 1; end
                     else begin set @inVal = 1; if @txt = 1 begin set @ob += @rp; set @ol += @rl; set @xc += @rx; end end
                  end
               end
            end
            else begin if @inVal = 1                                                                   /* inside a value literal at depth @depth + 1 */
            begin
               if @depth = 0 set @u = 1; else if @depth = 1 set @u = 2; else if @depth = 2 set @u = 4; else set @u = 8;
               if @r >= 2 * @u begin set @r -= 2 * @u; set @q += 2 * @u; end                             /* an escaped quote inside the value */
               else begin if @r >= @u                                                                        /* the value closes */
               begin
                  if @txt = 1 begin set @ob += substring(@qq, 1, @u); set @ol += @u; end set @r -= @u; set @q += @u; set @inVal = 0;
                  set @prevKind = 2; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @byList = 0; set @nextCtx = 0;
                  if @inList = 1 and @pd = @listDepth begin set @listCnt += 1; if @listKind in (0, 2) set @listKind = 2; else set @listKind = 3; end
                  if @valMode in (1, 3) set @valMode = 0;
               end
               else                                                                                    /* an outer literal breaks */
               begin
                  if @r >= 4 set @bdepth = 3; else if @r >= 2 set @bdepth = 2; else set @bdepth = 1; if @bdepth = 1 set @ub = 1; else if @bdepth = 2 set @ub = 2; else set @ub = 4;
                  if @txt = 1 begin set @ob += substring(@qq, 1, @ub); set @ol += @ub; end set @r -= @ub; set @q += @ub;
                  if @pendSet = 0 begin set @pendTop = @depth; set @pendVal = 1; set @pendSet = 1; end
                  set @pendFrom = @bdepth; set @depth = @bdepth - 1; set @inVal = 0;
               end end
            end
            else begin if @depth = 0                                                                     /* a literal opens at the top level */
            begin
               if @txt = 1 begin set @ob += N''''; set @ol += 1; end set @r -= 1; set @q += 1;
               set @decide = 1; set @decDepth = 1; set @decPos = @q; set @decUnit = 1;
            end
            else
            begin
               if @depth = 1 set @u = 1; else if @depth = 2 set @u = 2; else if @depth = 3 set @u = 4; else set @u = 8;                /* delimiter of the current literal */
               if @r >= 2 * @u                                                                            /* a nested literal opens */
               begin
                  if @txt = 1 begin set @ob += substring(@qq, 1, 2 * @u); set @ol += 2 * @u; end set @r -= 2 * @u; set @q += 2 * @u;
                  if @depth < 4 begin set @decide = 1; set @decDepth = @depth + 1; set @decPos = @q; set @decUnit = 2 * @u; end
               end
               else begin if @r >= @u                                                                           /* the current literal closes */
               begin
                  if @txt = 1 begin set @ob += substring(@qq, 1, @u); set @ol += @u; end set @r -= @u; set @q += @u;
                  if @pendSet = 0 begin set @pendTop = @depth; set @pendVal = 0; set @pendSet = 1; end
                  set @pendFrom = @depth; set @depth -= 1;
                  set @prevKind = 3; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @byList = 0; set @nextCtx = 0;
                  if @inList = 1 set @listPure = 0;
                  if @valMode = 2 set @rowPure = 0; else if @valMode in (1, 3) set @valMode = 0;
               end
               else                                                                                       /* an outer literal breaks */
               begin
                  if @r >= 4 set @bdepth = 3; else if @r >= 2 set @bdepth = 2; else set @bdepth = 1; if @bdepth = 1 set @ub = 1; else if @bdepth = 2 set @ub = 2; else set @ub = 4;
                  if @txt = 1 begin set @ob += substring(@qq, 1, @ub); set @ol += @ub; end set @r -= @ub; set @q += @ub;
                  if @pendSet = 0 begin set @pendTop = @depth; set @pendVal = 0; set @pendSet = 1; end
                  set @pendFrom = @bdepth; set @depth = @bdepth - 1;
               end end
            end end end
         end
      end
      else begin if @inVal = 1 begin set @k = 0; set @wsHit = 1; end                                   /* value content: skipped */
      else begin if @c collate Latin1_General_BIN2 <= N' ' or (@c = N'-' and @d = N'-') or (@c = N'/' and @d = N'*')
      begin                                                                                      /* a separator run: whitespace and comments -> one space, or one line feed */
         set @wsStart = @i; set @wsNl = 0; set @wsCmt = 0; set @j = @i; set @done = 0;
         while @done = 0 and @j <= @l
         begin
            if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
            if @j > @wo and @j <= @we set @d = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @d = convert(nvarchar(1), substring(@t, @j, 1)); else set @d = N'';
            if @d collate Latin1_General_BIN2 <= N' '
            begin
               if @d collate Latin1_General_BIN2 = @cr or @d collate Latin1_General_BIN2 = @lf set @wsNl = 1;
               set @j += 1;
            end
            else begin
               if @d = N'-' begin if @j + 1 > @wo and @j + 1 <= @we set @h1 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h1 = N''; end
               if @d = N'-' and @h1 = N'-'
               begin
                  set @wsCmt = 1; set @j += 2;
                  set @g1 = 1;
                  while @g1 = 1
                  begin
                     if @j <= @l begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
                     if @j <= @l and @h1 collate Latin1_General_BIN2 <> @cr and @h1 collate Latin1_General_BIN2 <> @lf begin set @j += 1; if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
                  end
               end
               else begin
                  if @d = N'/' begin if @j + 1 > @wo and @j + 1 <= @we set @h1 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h1 = N''; end
                  if @d = N'/' and @h1 = N'*'
                  begin
                     set @wsCmt = 1; set @j += 2; set @k = 1;
                     while @j <= @l and @k > 0
                     begin
                        if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                        if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                        if @h1 = N'/' begin if @j + 1 > @wo and @j + 1 <= @we set @h2 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h2 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h2 = N''; end
                        if @h1 = N'/' and @h2 = N'*' begin set @k += 1; set @j += 2; end
                        else begin
                           if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                           if @h1 = N'*' begin if @j + 1 > @wo and @j + 1 <= @we set @h2 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h2 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h2 = N''; end
                           if @h1 = N'*' and @h2 = N'/' begin set @k -= 1; set @j += 2; end
                           else set @j += 1;
                        end
                     end
                  end
                  else set @done = 1;
               end
            end
         end
         if @wsCmt = 1 or @j - @wsStart > 1 or @c collate Latin1_General_BIN2 <> N' '   /* a lone space stays; any other lone separator character becomes one space */
         begin
            if @txt = 1 begin if @wsStart > @seg begin begin if @ol + @xc - @ofl + @wsStart - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @wsStart - @seg > 3800 begin set @out += substring(@t, @seg, @wsStart - @seg); set @ofl += @wsStart - @seg; end else if @seg > @wo and @seg + @wsStart - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @wsStart - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @wsStart - @seg)); set @ol += @wsStart - @seg; end end
            if @wsStart > 1 begin if @wsNl = 1 begin set @ob += @elf; set @ol += 1; set @xc += @ex; end else begin set @ob += N' '; set @ol += 1; end end end   /* nothing before a run at position 1 (a leading comment) */
            set @seg = @j;
         end
         set @i = @j - 1; set @wsHit = 1; set @wsEnd = @j;
      end
      else begin if @c collate Latin1_General_BIN2 between N'0' and N'9'
           or ((@c = N'.' or @c = N'$') and @d collate Latin1_General_BIN2 between N'0' and N'9')
      begin                                                                                      /* a numeric literal */
         set @ns = @i; set @j = @i;
         if @c = N'0' and (@d collate Latin1_General_BIN2 = N'x' or @d collate Latin1_General_BIN2 = N'X')
         begin
            set @j = @i + 2;
            set @g1 = 1;
            while @g1 = 1
            begin
               if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
               if @h1 collate Latin1_General_BIN2 between N'0' and N'9' or @h1 collate Latin1_General_BIN2 between N'A' and N'F' or @h1 collate Latin1_General_BIN2 between N'a' and N'f' begin set @j += 1; if @j >= @we and @we < @l begin set @wo = @j - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
            end
         end
         else
         begin
            if @c = N'$' set @j += 1;
            set @g1 = 1;
            while @g1 = 1
            begin
               if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
               if @h1 collate Latin1_General_BIN2 between N'0' and N'9' set @j += 1; else set @g1 = 0;
            end
            if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
            if @h1 = N'.'
            begin
               set @j += 1;
               set @g1 = 1;
               while @g1 = 1
               begin
                  if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                  if @h1 collate Latin1_General_BIN2 between N'0' and N'9' set @j += 1; else set @g1 = 0;
               end
            end
            if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
            if @h1 collate Latin1_General_BIN2 = N'e' or @h1 collate Latin1_General_BIN2 = N'E'
            begin
               if @j + 1 > @wo and @j + 1 <= @we set @h1 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h1 = N'';
               if @h1 collate Latin1_General_BIN2 between N'0' and N'9' set @j += 2;
               else begin
                  if @j + 1 > @wo and @j + 1 <= @we set @h1 = substring(@w, @j + 1 - @wo, 1); else if @j + 1 >= 1 and @j + 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @j + 1, 1)); else set @h1 = N'';
                  if (@h1 = N'+' or @h1 = N'-') begin if @j + 2 > @wo and @j + 2 <= @we set @h2 = substring(@w, @j + 2 - @wo, 1); else if @j + 2 >= 1 and @j + 2 <= @l set @h2 = convert(nvarchar(1), substring(@t, @j + 2, 1)); else set @h2 = N''; end
                  if (@h1 = N'+' or @h1 = N'-') and @h2 collate Latin1_General_BIN2 between N'0' and N'9' set @j += 3;
               end
               set @g1 = 1;
               while @g1 = 1
               begin
                  if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N'';
                  if @h1 collate Latin1_General_BIN2 between N'0' and N'9' set @j += 1; else set @g1 = 0;
               end
            end
         end
         set @ne = @j - 1;
         if @keepNext = 1 or @afterTop = 1 or @byList = 1 set @keep = 1; else set @keep = 0;
         if @cn >= 1 and (@ck1 in (1, 3) or (@ck1 = 2 and @cd1 = @pd and @ca1 >= 2)) set @keep = 1;
         if @cn >= 2 and (@ck2 in (1, 3) or (@ck2 = 2 and @cd2 = @pd and @ca2 >= 2)) set @keep = 1;
         if @cn >= 3 and (@ck3 in (1, 3) or (@ck3 = 2 and @cd3 = @pd and @ca3 >= 2)) set @keep = 1;
         if @keep = 0
         begin
            if @txt = 1 begin if @ns > @seg begin begin if @ol + @xc - @ofl + @ns - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @ns - @seg > 3800 begin set @out += substring(@t, @seg, @ns - @seg); set @ofl += @ns - @seg; end else if @seg > @wo and @seg + @ns - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @ns - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @ns - @seg)); set @ol += @ns - @seg; end end
            set @ob += @rp; set @ol += @rl; set @xc += @rx; end set @seg = @ne + 1;
         end
         set @i = @ne;
         set @prevKind = 2; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @nextCtx = 0;
         if @inList = 1 and @pd = @listDepth begin set @listCnt += 1; if @listKind in (0, 1) set @listKind = 1; else set @listKind = 3; end
         if @valMode in (1, 3) set @valMode = 0;
      end
      else begin if @c = N'[' or @c = N'"' or @c collate Latin1_General_BIN2 between N'A' and N'Z' or @c collate Latin1_General_BIN2 between N'a' and N'z'
           or @c = N'_' or @c = N'@' or @c = N'#' or @c = N'$' or @c collate Latin1_General_BIN2 > N'~'
      begin                                                                                      /* an identifier, regular or delimited: a keyword, a name, or the start of a name sequence */
         set @is = @i; set @np = 0; set @role = 0; set @sk = 0; set @st = 0; set @pesc = 0; set @seqDone = 0; set @sj = @i;
         if @c = N'[' or @c = N'"' set @dl = 1; else set @dl = 0;
         if @i <= @seqEnd set @inSeq = 1; else set @inSeq = 0;
         if @c <> N'@'
         begin                                                                                   /* the name sequence that starts here: up to four parts separated by dots */
            set @j = @i; set @done = 0;
            while @done = 0 and @np < 4
            begin
               set @ps = @j; 
               if @j > @wo and @j <= @we set @d = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @d = convert(nvarchar(1), substring(@t, @j, 1)); else set @d = N'';
               if @d = N'[' or @d = N'"'
               begin
                  if @d = N'[' set @e2 = N']'; else begin set @e2 = N'"'; if @np = 0 set @pesc = 1; end
                  set @k = @j + 1; set @ok = 0;
                  while @k <= @l and @ok = 0
                  begin
                     if @k >= @we and @we < @l begin set @wo = @k - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                     if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N'';
                     if @d = @e2 begin 
                     if @k + 1 > @wo and @k + 1 <= @we set @h1 = substring(@w, @k + 1 - @wo, 1); else if @k + 1 >= 1 and @k + 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @k + 1, 1)); else set @h1 = N'';
                     if @h1 = @e2 set @k += 2; else set @ok = 1; end
                     else
                     begin
                        if @np = 0 and (@d collate Latin1_General_BIN2 = N'\' or @d collate Latin1_General_BIN2 = N'"' or @d collate Latin1_General_BIN2 < N' ') set @pesc = 1;
                        set @k += 1;
                     end
                  end
                  set @pe = @k; set @j = @k + 1;
               end
               else begin if (@d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d = N'_' or @d = N'#' or @d = N'$' or @d collate Latin1_General_BIN2 > N'~')
               begin
                  set @k = @j + 1; 
                  if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N'';
                  while @k <= @l and (@d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d collate Latin1_General_BIN2 between N'0' and N'9' or @d = N'_' or @d = N'@' or @d = N'#' or @d = N'$' or @d collate Latin1_General_BIN2 > N'~') begin set @k += 1; 
                  if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N''; end
                  set @pe = @k - 1; set @j = @k;
               end
               else set @pe = @j - 1; end                                                             /* an empty part, as in db..object */
               set @np += 1;
               if @np = 1 begin set @p1s = @ps; set @p1e = @pe; end else if @np = 2 begin set @p2s = @ps; set @p2e = @pe; end else if @np = 3 begin set @p3s = @ps; set @p3e = @pe; end else begin set @p4s = @ps; set @p4e = @pe; end
               if @trk = 1 and @np < 4 begin if @j > @wo and @j <= @we set @h1 = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @h1 = convert(nvarchar(1), substring(@t, @j, 1)); else set @h1 = N''; end
               if @trk = 1 and @np < 4 and @h1 = N'.' set @j += 1; else set @done = 1;   /* without tracking only the first part is read */
            end
            set @sj = @j;
         end
         if @dl = 0
         begin                                                                                   /* the first identifier */
            if @c = N'@'
            begin
               set @j = @i + 1; set @done = 0;
               while @done = 0
               begin
                  if @j > @wo and @j <= @we set @d = substring(@w, @j - @wo, 1); else if @j >= 1 and @j <= @l set @d = convert(nvarchar(1), substring(@t, @j, 1)); else set @d = N'';
                  if @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d collate Latin1_General_BIN2 between N'0' and N'9'
                     or @d = N'_' or @d = N'@' or @d = N'#' or @d = N'$' or @d collate Latin1_General_BIN2 > N'~' set @j += 1;
                  else set @done = 1;
               end
               set @je = @j - 1; set @sj = @j;
               if @namePos = 1 begin set @nmc += 1; if @nk <> 3 set @namePos = 0; end           /* a table variable, or a name held in a variable */
            end
            else set @je = @p1e;
            set @wl = @je - @is + 1;
            if @wl > 128 begin if @is > @wo and @is + 128 - 1 <= @we set @ident = substring(@w, @is - @wo, 128); else set @ident = convert(nvarchar(4000), substring(@t, @is, 128)); end else begin if @is > @wo and @is + @wl - 1 <= @we set @ident = substring(@w, @is - @wo, @wl); else set @ident = convert(nvarchar(4000), substring(@t, @is, @wl)); end
         end
         /* statement and clause keywords: dispatched on the first letter and the length before one collated comparison */
         if @trk = 1 and @np = 1 and @dl = 0 and @wl between 2 and 11 begin if @is - 1 > @wo and @is - 1 <= @we set @h1 = substring(@w, @is - 1 - @wo, 1); else if @is - 1 >= 1 and @is - 1 <= @l set @h1 = convert(nvarchar(1), substring(@t, @is - 1, 1)); else set @h1 = N''; end
         if @trk = 1 and @np = 1 and @dl = 0 and @wl between 2 and 11 and @h1 <> N'.'
            begin if @c collate Latin1_General_BIN2 in (N's', N'S')
            begin
               if @wl = 6 and @ident collate Latin1_General_CI_AS = N'select' set @sk = 1;
               else if @wl = 3 and @ident collate Latin1_General_CI_AS = N'set' set @sk = 8;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'save' set @sk = 25;
               else if @wl = 8 and @ident collate Latin1_General_CI_AS = N'shutdown' set @sk = 51;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'f', N'F')
            begin
               if @wl = 4 and @ident collate Latin1_General_CI_AS = N'from' set @sk = 75;
               else if @wl = 3 and @ident collate Latin1_General_CI_AS = N'for' set @sk = 64;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'fetch' set @sk = 36;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'full' set @sk = 70;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'i', N'I')
            begin
               if @wl = 2 and @ident collate Latin1_General_CI_AS = N'if' set @sk = 10;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'into' set @sk = 73;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'insert' set @sk = 2;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'inner' set @sk = 70;
               else if @wl = 9 and @ident collate Latin1_General_CI_AS = N'intersect' set @sk = 63;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'a', N'A')
            begin
               if @wl = 2 and @ident collate Latin1_General_CI_AS = N'as' set @sk = 67;
               else if @wl = 3 and @ident collate Latin1_General_CI_AS = N'all' set @sk = 61;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'alter' set @sk = 16;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'atomic' set @sk = 52;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'e', N'E')
            begin
               if @wl = 3 and @ident collate Latin1_General_CI_AS = N'end' set @sk = 13;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'else' set @sk = 14;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'exec' set @sk = 6;
               else if @wl = 7 and @ident collate Latin1_General_CI_AS = N'execute' set @sk = 6;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'except' set @sk = 62;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'd', N'D')
            begin
               if @wl = 6 and @ident collate Latin1_General_CI_AS = N'delete' set @sk = 4;
               else if @wl = 7 and @ident collate Latin1_General_CI_AS = N'declare' set @sk = 9;
               else if @wl = 7 and @ident collate Latin1_General_CI_AS = N'default' set @sk = 76;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'drop' set @sk = 17;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'deny' set @sk = 32;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'dbcc' set @sk = 38;
               else if @wl = 10 and @ident collate Latin1_General_CI_AS = N'deallocate' set @sk = 37;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'u', N'U')
            begin
               if @wl = 6 and @ident collate Latin1_General_CI_AS = N'update' set @sk = 3;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'union' set @sk = 60;
               else if @wl = 3 and @ident collate Latin1_General_CI_AS = N'use' set @sk = 26;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'w', N'W')
            begin
               if @wl = 4 and @ident collate Latin1_General_CI_AS = N'with' set @sk = 7;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'while' set @sk = 11;
               else if @wl = 7 and @ident collate Latin1_General_CI_AS = N'waitfor' set @sk = 30;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N't', N'T')
            begin
               if @wl = 4 and @ident collate Latin1_General_CI_AS = N'then' set @sk = 65;
               else if @wl = 2 and @ident collate Latin1_General_CI_AS = N'to' set @sk = 72;
               else if @wl = 3 and @ident collate Latin1_General_CI_AS = N'try' set @sk = 46;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'tran' set @sk = 49;
               else if @wl = 11 and @ident collate Latin1_General_CI_AS = N'transaction' set @sk = 49;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'throw' set @sk = 22;
               else if @wl = 8 and @ident collate Latin1_General_CI_AS = N'truncate' set @sk = 18;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'o', N'O')
            begin
               if @wl = 2 and @ident collate Latin1_General_CI_AS = N'on' set @sk = 66;
               else if @wl = 2 and @ident collate Latin1_General_CI_AS = N'or' set @sk = 71;
               else if @wl = 2 and @ident collate Latin1_General_CI_AS = N'of' set @sk = 68;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'open' set @sk = 34;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'outer' set @sk = 70;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'c', N'C')
            begin
               if @wl = 4 and @ident collate Latin1_General_CI_AS = N'case' set @sk = 48;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'create' set @sk = 15;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'commit' set @sk = 23;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'close' set @sk = 35;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'catch' set @sk = 47;
               else if @wl = 8 and @ident collate Latin1_General_CI_AS = N'continue' set @sk = 29;
               else if @wl = 10 and @ident collate Latin1_General_CI_AS = N'checkpoint' set @sk = 41;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'b', N'B')
            begin
               if @wl = 5 and @ident collate Latin1_General_CI_AS = N'begin' set @sk = 12;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'break' set @sk = 28;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'bulk' set @sk = 43;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'backup' set @sk = 39;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'r', N'R')
            begin
               if @wl = 6 and @ident collate Latin1_General_CI_AS = N'return' set @sk = 19;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'rows' set @sk = 69;
               else if @wl = 3 and @ident collate Latin1_General_CI_AS = N'row' set @sk = 69;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'right' set @sk = 70;
               else if @wl = 8 and @ident collate Latin1_General_CI_AS = N'rollback' set @sk = 24;
               else if @wl = 9 and @ident collate Latin1_General_CI_AS = N'raiserror' set @sk = 21;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'revoke' set @sk = 33;
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'revert' set @sk = 45;
               else if @wl = 7 and @ident collate Latin1_General_CI_AS = N'restore' set @sk = 40;
               else if @wl = 11 and @ident collate Latin1_General_CI_AS = N'reconfigure' set @sk = 50;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'm', N'M')
            begin
               if @wl = 5 and @ident collate Latin1_General_CI_AS = N'merge' set @sk = 5;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'p', N'P')
            begin
               if @wl = 5 and @ident collate Latin1_General_CI_AS = N'print' set @sk = 20;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'g', N'G')
            begin
               if @wl = 2 and @ident collate Latin1_General_CI_AS = N'go' set @sk = 44;
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'goto' set @sk = 27;
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'grant' set @sk = 31;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'v', N'V')
            begin
               if @wl = 6 and @ident collate Latin1_General_CI_AS = N'values' set @sk = 74;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'l', N'L')
            begin
               if @wl = 4 and @ident collate Latin1_General_CI_AS = N'left' set @sk = 70;
               else set @sk = 0;
            end
            else if @c collate Latin1_General_BIN2 in (N'k', N'K')
            begin
               if @wl = 4 and @ident collate Latin1_General_CI_AS = N'kill' set @sk = 42;
               else set @sk = 0;
            end
            else set @sk = 0; end
         if @sk > 0
         begin
            set @tk = @sk;
            if @sk = 48 set @cdp += 1;                                                           /* case ... end is an expression */
            else if @sk = 13 and @cdp > 0 begin set @cdp -= 1; set @sk = 0; end
            else if @sk = 14 and @cdp > 0 set @sk = 0;
         end
         /* a statement starts or ends here: only outside parentheses; inside a string literal only at its first word, at the start of a line, after a semicolon, or once a statement has started there */
         if @sk > 0 and @pq <= 0 and (@lvl = 0 or @sn > 0 or @litFirst = 1 or @ptk = 90 or (@wsNl = 1 and @wsEnd = @is))
         begin
            if @sk <= 51 and @sk not in (46, 47, 48)
            begin
               set @nw = N'';
               if (@sk in (10, 16, 17) and @sc in (16, 17)) or @sk = 3
               begin                                                                             /* the next word, or an opening parenthesis */
                  set @k = @sj; 
                  set @g1 = 1;
                  while @g1 = 1
                  begin
                     if @k <= @l begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                     if @k <= @l and @h1 collate Latin1_General_BIN2 <= N' ' begin set @k += 1; if @k >= @we and @we < @l begin set @wo = @k - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
                  end
                  set @x = @k;
                  set @g1 = 1;
                  while @g1 = 1
                  begin
                     if @x - @k < 16 begin if @x > @wo and @x <= @we set @h1 = substring(@w, @x - @wo, 1); else if @x >= 1 and @x <= @l set @h1 = convert(nvarchar(1), substring(@t, @x, 1)); else set @h1 = N''; end
                     if @x - @k < 16 and (@h1 collate Latin1_General_BIN2 between N'A' and N'Z' or @h1 collate Latin1_General_BIN2 between N'a' and N'z' or @h1 = N'_') set @x += 1; else set @g1 = 0;
                  end
                  if @x > @k begin if @k > @wo and @k + @x - @k - 1 <= @we set @nw = substring(@w, @k - @wo, @x - @k); else set @nw = convert(nvarchar(4000), substring(@t, @k, @x - @k)); end else begin
                     if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N'';
                     if @h1 = N'(' set @nw = N'(';
                  end
               end
               if @sk = 44 set @st = 0;
               else if @hdr = 2 set @st = 0;
               else if @hdr = 1 and @ptk <> 67 and @sk not in (12, 19) set @st = 0;
               else if @gr = 1 and @sk not in (31, 32, 33) set @st = 0;
               else if @sk = 1
               begin
                  if @fIns = 1 or @fCte = 1 set @st = 3;
                  else if @ptk in (60, 61, 62, 63, 64, 19) set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 2
               begin
                  if @fCte = 1 set @st = 3;
                  else if @ptk in (65, 43) set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 3
               begin
                  if @fCte = 1 set @st = 3;
                  else if @ptk in (65, 64) set @st = 0;
                  else if @ptk = 66 and @sc in (15, 16) set @st = 0;
                  else if @nw = N'(' set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 4
               begin
                  if @fCte = 1 set @st = 3;
                  else if @ptk = 65 set @st = 0;
                  else if @ptk = 66 and @sc in (15, 16) set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 5
               begin
                  if @fCte = 1 set @st = 3;
                  else if @ptk = 70 set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 6
               begin
                  if @fIns = 1 set @st = 3;
                  else if @ptk = 7 set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 7
               begin
                  if @ptk = 52 set @st = 0;
                  else if @sn = 0 or @hdr = 1 set @st = 1;
                  else set @st = 0;
               end
               else if @sk = 8
               begin
                  if @fUpd = 1 set @st = 3;
                  else if @ptk = 3 set @st = 0;
                  else if @sc in (15, 16) and @hdr = 0 set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 10
               begin
                  if @sc in (16, 17) and @nw collate Latin1_General_CI_AS = N'exists' set @st = 0;
                  else set @st = 1;
               end
               else if @sk in (12, 13, 14) set @st = 2;
               else if @sk = 49
               begin
                  if @ptk = 12 set @st = 1;
                  else set @st = 0;
               end
               else if @sk = 16
               begin
                  if @ptk = 71 set @st = 0;
                  else if @sc = 16 and @nw collate Latin1_General_CI_AS = N'column' set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 17
               begin
                  if @sc = 16 and @nw collate Latin1_General_CI_AS not in (N'table', N'view', N'procedure', N'proc', N'function', N'trigger', N'index', N'database', N'schema', N'type', N'statistics', N'sequence', N'synonym', N'user', N'login', N'role') set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 22
               begin
                  if @sn = 0 set @st = 1;
                  else set @st = 0;
               end
               else if @sk = 24
               begin
                  if @ptk = 7 set @st = 0;
                  else set @st = 1;
               end
               else if @sk in (31, 32, 33)
               begin
                  if @ptk in (7, 33) set @st = 0;
                  else set @st = 1;
               end
               else if @sk = 36
               begin
                  if @ptk = 69 set @st = 0;
                  else set @st = 1;
               end
               else set @st = 1;
               if @sk = 44 and @lvl = 0 and (@is = 1 or (@wsNl = 1 and @wsEnd = @is))
               begin                                                                             /* GO alone on its line */
                  set @k = @sj;
                  set @g1 = 1;
                  while @g1 = 1
                  begin
                     if @k < @l begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                     if @k < @l and @h1 collate Latin1_General_BIN2 <= N' ' and @h1 collate Latin1_General_BIN2 <> @cr and @h1 collate Latin1_General_BIN2 <> @lf set @k += 1; else set @g1 = 0;
                  end
                  if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N'';
                  if @k >= @l or @h1 collate Latin1_General_BIN2 = @cr or @h1 collate Latin1_General_BIN2 = @lf or @h1 collate Latin1_General_BIN2 between N'0' and N'9' set @st = 2;
               end
               if @st in (1, 2)
               begin
                  if @st = 1 set @rq = 2; else set @rq = 1;
                  set @rqSk = @sk;
                  if @sk = 49 begin set @nsb = @bgPos; set @nob = @bgOut; end else begin set @nsb = @is; set @nob = @ol + @is - @seg; end
                  if @sk = 12 begin set @bgPos = @is; set @bgOut = @ol + @is - @seg; end
                  set @namePos = 0; set @fromList = 0; set @afterIndex = 0;
               end
               else begin if @st = 3
               begin                                                                             /* the keyword continues the statement */
                  if @fCte = 1 and @sk in (1, 2, 3, 4, 5)
                  begin
                     set @fCte = 0; set @cteExp = 0; set @sc = @sk;
                     if @sk = 1 set @sty = N'SELECT';
                     else if @sk = 2 set @sty = N'INSERT';
                     else if @sk = 3 set @sty = N'UPDATE';
                     else if @sk = 4 set @sty = N'DELETE';
                     else set @sty = N'MERGE';
                     if @sk = 2 set @fIns = 1; else if @sk = 3 set @fUpd = 1;
                  end
                  else if @sk = 8 set @fUpd = 0;
                  else set @fIns = 0;
               end end
            end
            if @sk in (74, 76) set @fIns = 0;
            else if @sk = 73 and @sc = 1 and @sty = N'SELECT' set @sty = N'SELECT INTO';
            else if @sk in (72, 75) and @gr = 1 set @gr = 0;
         end
         if @trk = 1 and @inSeq = 0
         begin
            /* CREATE, ALTER, DROP: the kind of object completes the statement type */
            if @ddl = 1 and @dl = 0 and @c <> N'@'
            begin
               if @wl = 5 and @ident collate Latin1_General_CI_AS = N'table' set @kind = N'TABLE';
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'view' set @kind = N'VIEW';
               else if @wl in (4, 9) and @ident collate Latin1_General_CI_AS in (N'proc', N'procedure') set @kind = N'PROCEDURE';
               else if @wl = 8 and @ident collate Latin1_General_CI_AS = N'function' set @kind = N'FUNCTION';
               else if @wl = 7 and @ident collate Latin1_General_CI_AS = N'trigger' set @kind = N'TRIGGER';
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'index' set @kind = N'INDEX';
               else if @wl = 8 and @ident collate Latin1_General_CI_AS = N'database' set @kind = N'DATABASE';
               else if @wl = 6 and @ident collate Latin1_General_CI_AS = N'schema' set @kind = N'SCHEMA';
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'type' set @kind = N'TYPE';
               else if @wl = 10 and @ident collate Latin1_General_CI_AS = N'statistics' set @kind = N'STATISTICS';
               else if @wl = 8 and @ident collate Latin1_General_CI_AS = N'sequence' set @kind = N'SEQUENCE';
               else if @wl = 7 and @ident collate Latin1_General_CI_AS = N'synonym' set @kind = N'SYNONYM';
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'user' set @kind = N'USER';
               else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'login' set @kind = N'LOGIN';
               else if @wl = 4 and @ident collate Latin1_General_CI_AS = N'role' set @kind = N'ROLE';
               else set @kind = null;
               if @kind is not null
               begin
                  set @sty = @sty + N' ' + @kind; set @ddl = 0;
                  if @sc in (15, 16) and @kind collate Latin1_General_BIN2 in (N'PROCEDURE', N'FUNCTION', N'TRIGGER') set @hdr = 1;
                  else if @sc in (15, 16) and @kind collate Latin1_General_BIN2 = N'VIEW' set @hdr = 2;
               end
               else if @ident collate Latin1_General_CI_AS not in (N'or', N'alter', N'unique', N'clustered', N'nonclustered', N'columnstore', N'external', N'xml', N'spatial', N'primary') set @ddl = 0;
            end
            /* WITH: the names of the common table expressions are not objects */
            if @cteExp = 1 and @pq <= 0 and @np = 1 and @sk = 0
            begin
               set @cteExp = 0;
               if @cteN < 8
               begin
                  set @cteN += 1;
                  if @dl = 1 begin 
                  if @p1e - @is - 1 > 128 begin if @is + 1 > @wo and @is + 1 + 128 - 1 <= @we set @nm = substring(@w, @is + 1 - @wo, 128); else set @nm = convert(nvarchar(4000), substring(@t, @is + 1, 128)); end else begin if @is + 1 > @wo and @is + 1 + @p1e - @is - 1 - 1 <= @we set @nm = substring(@w, @is + 1 - @wo, @p1e - @is - 1); else set @nm = convert(nvarchar(4000), substring(@t, @is + 1, @p1e - @is - 1)); end end else set @nm = @ident;
                  if @cteN = 1 set @c1 = @nm; else if @cteN = 2 set @c2 = @nm; else if @cteN = 3 set @c3 = @nm; else if @cteN = 4 set @c4 = @nm; else if @cteN = 5 set @c5 = @nm; else if @cteN = 6 set @c6 = @nm; else if @cteN = 7 set @c7 = @nm; else set @c8 = @nm;
               end
            end
            /* UPDATE alias ... FROM table alias: the alias after a table of the FROM clause names the target */
            if @tgt is not null and @np = 1 and @sk = 0 and @namePos = 0 and @sn > 0 and (@aliasExp = 1 or @aliasOK = 1 or @prevKind = 3 or (@prevKind = 1 and (@prevKw = 0 or @ptk = 67)))
            begin
               if @dl = 1 begin 
               if @p1e - @is - 1 > 128 begin if @is + 1 > @wo and @is + 1 + 128 - 1 <= @we set @nm = substring(@w, @is + 1 - @wo, 128); else set @nm = convert(nvarchar(4000), substring(@t, @is + 1, 128)); end else begin if @is + 1 > @wo and @is + 1 + @p1e - @is - 1 - 1 <= @we set @nm = substring(@w, @is + 1 - @wo, @p1e - @is - 1); else set @nm = convert(nvarchar(4000), substring(@t, @is + 1, @p1e - @is - 1)); end end else set @nm = @ident;
               if @nm collate Latin1_General_CI_AS = @tgt
               begin                                                                             /* the alias of a listed table: that table is written; of a temporary table, a table variable or a derived table: nothing is listed */
                  if @aliasExp = 1
                  begin
                     set @onn += 1; if @rows = 1 begin set @row = N'[' + convert(nvarchar(11), @sn) + N',' + convert(nvarchar(11), @onn) + N',2,' + @lastRest;
                     if @orl - @orf + len(@row) > 3900 begin set @orr += @orb; set @orb = N''; set @orf = @orl; end if @orl > 0 set @orb += N','; set @orb += @row; set @orl += len(@row) + 1; end
                  end
                  set @tgt = null;
               end
            end
            if @sk <> 67 set @aliasExp = 0;
            /* a word outside any statement of the batch: a procedure called by name when it is the first word, else unknown; a label is skipped */
            if @sn = 0 and @rq = 0 and @lvl = 0 and @pq <= 0 and @sk = 0 and @c <> N'@' begin if @sj > @wo and @sj <= @we set @h1 = substring(@w, @sj - @wo, 1); else if @sj >= 1 and @sj <= @l set @h1 = convert(nvarchar(1), substring(@t, @sj, 1)); else set @h1 = N''; end
            if @sn = 0 and @rq = 0 and @lvl = 0 and @pq <= 0 and @sk = 0 and @c <> N'@' and @h1 <> N':'
            begin
               set @snMax += 1; set @sn = @snMax; set @ssb = @is; set @sob = @ol + @is - @seg; set @slv = 0; set @spar = 0; set @onn = 0; set @sdb = @use0; set @nmc = 0; set @ske = @is;
               if @snMax = 1 begin set @sty = N'EXECUTE'; set @sc = 6; set @namePos = 1; set @nk = 3; end
               else begin set @sty = N'UNKNOWN'; set @sc = 0; end
            end
         end
         /* the role of the name sequence: 1 database after USE, 3 object, 4 column */
         if @trk = 1 and @c <> N'@' and @inSeq = 0
         begin
            if @namePos = 3 set @role = 1;
            else begin if @namePos = 1 set @role = 3;
            else begin if @np >= 2
            begin
               set @k = @sj; 
               set @g1 = 1;
               while @g1 = 1
               begin
                  if @k <= @l begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                  if @k <= @l and @h1 collate Latin1_General_BIN2 <= N' ' begin set @k += 1; if @k >= @we and @we < @l begin set @wo = @k - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
               end
               if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N'';
               if @h1 = N'(' set @role = 3; else set @role = 4;                 /* a function reference, or a column reference */
            end end end
            if @role = 3 and @np = 1 and @dl = 0 and ((@sk between 1 and 51 and @sk not in (22, 44, 46, 47)) or (@wl <= 12
               and @ident collate Latin1_General_CI_AS in (N'from', N'into', N'top', N'with', N'as', N'table', N'index', N'view', N'procedure', N'proc', N'function', N'trigger', N'synonym', N'on', N'join', N'select', N'where', N'using', N'set', N'values', N'when', N'then', N'else', N'end', N'exec', N'execute', N'declare', N'begin', N'if', N'update', N'delete', N'insert', N'merge', N'apply', N'all', N'distinct', N'inner', N'left', N'right', N'full', N'cross', N'outer', N'and', N'or', N'not', N'in', N'is', N'null', N'like', N'between', N'exists', N'case', N'group', N'order', N'by', N'having', N'union', N'except', N'intersect', N'option', N'output', N'default', N'returns', N'go', N'nolock', N'readpast', N'bulk', N'xml', N'for', N'primary', N'key', N'unique', N'clustered', N'nonclustered', N'identity', N'constraint', N'check', N'partition', N'to', N'add', N'drop', N'alter', N'create', N'column', N'rebuild', N'reorganize', N'switch', N'truncate')))
               set @role = 0;
            if @role = 3 and @np = 1 and @dl = 0 and @wl = 1 and @c collate Latin1_General_BIN2 in (N'N', N'n') begin if @sj > @wo and @sj <= @we set @h1 = substring(@w, @sj - @wo, 1); else if @sj >= 1 and @sj <= @l set @h1 = convert(nvarchar(1), substring(@t, @sj, 1)); else set @h1 = N''; end
            if @role = 3 and @np = 1 and @dl = 0 and @wl = 1 and @c collate Latin1_General_BIN2 in (N'N', N'n') and @h1 = N'''' set @role = 0;   /* the N of a Unicode literal */
            /* the object row, or the database of USE */
            if @role in (1, 3)
            begin
               if @role = 1 set @emit = 2; else begin set @emit = 1; set @nmc += 1; end
               if @np = 1 begin set @ps = @p1s; set @pe = @p1e; end else if @np = 2 begin set @ps = @p2s; set @pe = @p2e; end else if @np = 3 begin set @ps = @p3s; set @pe = @p3e; end else begin set @ps = @p4s; set @pe = @p4e; end
               if @role = 3
               begin
                  if @pe < @ps set @emit = 0;
                  else
                  begin
                     if @ps > @wo and @ps <= @we set @d = substring(@w, @ps - @wo, 1); else if @ps >= 1 and @ps <= @l set @d = convert(nvarchar(1), substring(@t, @ps, 1)); else set @d = N'';
                     
                     if @d = N'[' or @d = N'"' begin if @ps + 1 > @wo and @ps + 1 <= @we set @d = substring(@w, @ps + 1 - @wo, 1); else if @ps + 1 >= 1 and @ps + 1 <= @l set @d = convert(nvarchar(1), substring(@t, @ps + 1, 1)); else set @d = N''; end
                     if @d = N'#' or @d = N'@' set @emit = 0;                                    /* temporary tables are not listed */
                  end
                  if @namePos = 1 and @nk = 5 set @emit = 0;                                     /* an index name, or the name after a keyword that names no object here */
                  if @emit = 1 and @np = 1 and @dl = 0 and @cteN > 0 and @ident collate Latin1_General_CI_AS in (@c1, @c2, @c3, @c4, @c5, @c6, @c7, @c8) set @emit = 0;
                  if @emit = 1 and @depth > 0
                  begin
                     if @is = @partPos set @emit = 0;                                            /* the end of a name that starts outside the literal */
                     else begin
                        if @sj > @wo and @sj <= @we set @h1 = substring(@w, @sj - @wo, 1); else if @sj >= 1 and @sj <= @l set @h1 = convert(nvarchar(1), substring(@t, @sj, 1)); else set @h1 = N'';
                        if @h1 = N''''
                        begin                                                                       /* a name that continues outside the literal */
                           set @k = @sj; 
                           set @g1 = 1;
                           while @g1 = 1
                           begin
                              if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N'';
                              if @h1 = N'''' set @k += 1; else set @g1 = 0;
                           end
                           set @g1 = 1;
                           while @g1 = 1
                           begin
                              if @k <= @l begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                              if @k <= @l and @h1 collate Latin1_General_BIN2 <= N' ' begin set @k += 1; if @k >= @we and @we < @l begin set @wo = @k - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
                           end
                           if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N'';
                           if @h1 = N'+' set @emit = 0;
                        end
                     end
                  end
                  if @emit = 1
                  begin
                     set @fp = 0; set @k = @sj; 
                     set @g1 = 1;
                     while @g1 = 1
                     begin
                        if @k <= @l begin if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N''; end
                        if @k <= @l and @h1 collate Latin1_General_BIN2 <= N' ' begin set @k += 1; if @k >= @we and @we < @l begin set @wo = @k - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end end else set @g1 = 0;
                     end
                     if @k > @wo and @k <= @we set @h1 = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @h1 = convert(nvarchar(1), substring(@t, @k, 1)); else set @h1 = N'';
                     if @h1 = N'(' set @fp = 1;
                     if @pe - @ps + 1 > 128 begin if @ps > @wo and @ps + 128 - 1 <= @we set @pw = substring(@w, @ps - @wo, 128); else set @pw = convert(nvarchar(4000), substring(@t, @ps, 128)); end else begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @pw = substring(@w, @ps - @wo, @pe - @ps + 1); else set @pw = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end
                     if @fp = 1 and @np >= 2 and (@pw collate Latin1_General_CI_AS in (N'nodes', N'value', N'query', N'exist', N'modify', N'write', N'ToString', N'GetAncestor', N'GetDescendant', N'GetLevel', N'IsDescendantOf', N'GetReparentedValue') or substring(@pw, 1, 2) collate Latin1_General_BIN2 = N'ST') set @emit = 0;   /* methods of xml and CLR types */
                     else if @fp = 1 and @np = 1 and @pw collate Latin1_General_CI_AS in (N'openjson', N'openrowset', N'openquery', N'opendatasource', N'openxml', N'string_split', N'containstable', N'freetexttable', N'changetable', N'generate_series') set @emit = 0;
                     else if @np = 1 and @dl = 0 and @pw collate Latin1_General_CI_AS in (N'inserted', N'deleted') set @emit = 0;
                     else if @np = 1 and @dl = 0 and @wl = 10 and @ptk = 3 and @pw collate Latin1_General_CI_AS = N'statistics' set @emit = 3;
                  end
               end
               if @emit in (1, 2)
               begin
                  if @sn > 0 set @esn = @sn; else if @lvl = 1 set @esn = @x_sn; else set @esn = 0;
                  if @esn = 0 and @emit = 1 set @emit = 0;
               end
               if @rows = 1 and @emit in (1, 2)
               begin
                  set @sysObj = 0;
                  if @maskNames = 1 and @role = 3
                  begin
                     if @np >= 2 begin if @np = 2 set @ps = @p1s; else if @np = 3 set @ps = @p2s; else set @ps = @p3s; if @np = 2 set @pe = @p1e; else if @np = 3 set @pe = @p2e; else set @pe = @p3e; 
                     if @pe >= @ps begin if @pe - @ps + 1 > 0 begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @hs = substring(@w, @ps - @wo, @pe - @ps + 1); else set @hs = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end else set @hs = N''; end
                     if @pe >= @ps and @hs collate Latin1_General_CI_AS in (N'sys', N'[sys]', N'INFORMATION_SCHEMA', N'[INFORMATION_SCHEMA]') set @sysObj = 1; end
                     if @np >= 3 begin if @np = 3 set @ps = @p1s; else set @ps = @p2s; if @np = 3 set @pe = @p1e; else set @pe = @p2e; 
                     if @pe >= @ps begin if @pe - @ps + 1 > 0 begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @hs = substring(@w, @ps - @wo, @pe - @ps + 1); else set @hs = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end else set @hs = N''; end
                     if @pe >= @ps and @hs collate Latin1_General_CI_AS in (N'master', N'msdb', N'model', N'[master]', N'[msdb]', N'[model]') set @sysObj = 1; end
                  end
                  set @rest = N''; if @emit = 2 set @x = @np; else set @x = @np - 3;
                  while @x <= @np
                  begin                                                                          /* server, database, schema, object: the delimiters removed, a masked part null */
                     if @x < 1 set @pj = N'null';
                     else
                     begin
                        if @x = 1 set @ps = @p1s; else if @x = 2 set @ps = @p2s; else if @x = 3 set @ps = @p3s; else set @ps = @p4s; if @x = 1 set @pe = @p1e; else if @x = 2 set @pe = @p2e; else if @x = 3 set @pe = @p3e; else set @pe = @p4e;
                        if @emit = 2 set @pr = 1; else begin if @np - @x = 0 set @pr = 3;
                        else if @np - @x = 1 set @pr = 2;
                        else if @np - @x = 2 set @pr = 1;
                        else set @pr = 5; end
                        if @pe < @ps set @pj = N'null';
                        else
                        begin
                           if @ps > @wo and @ps <= @we set @d = substring(@w, @ps - @wo, 1); else if @ps >= 1 and @ps <= @l set @d = convert(nvarchar(1), substring(@t, @ps, 1)); else set @d = N'';
                           if @pe - @ps + 1 > 128 begin if @ps > @wo and @ps + 128 - 1 <= @we set @pw = substring(@w, @ps - @wo, 128); else set @pw = convert(nvarchar(4000), substring(@t, @ps, 128)); end else begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @pw = substring(@w, @ps - @wo, @pe - @ps + 1); else set @pw = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end
                           set @pm = 0;
                           if @maskNames = 1 and @d <> N'$'
                           begin
                              if @pr = 1 and @kDb = 0 and @pw collate Latin1_General_CI_AS not in (N'master', N'tempdb', N'msdb', N'model', N'[master]', N'[tempdb]', N'[msdb]', N'[model]') set @pm = 1;
                              else if @pr = 2 and @kSch = 0 and @pw collate Latin1_General_CI_AS not in (N'dbo', N'sys', N'INFORMATION_SCHEMA', N'[dbo]', N'[sys]', N'[INFORMATION_SCHEMA]') set @pm = 1;
                              else if @pr = 3 and @kObj = 0 and @sysObj = 0 and substring(@pw, 1, 3) collate Latin1_General_CI_AS not in (N'sp_', N'xp_') and substring(@pw, 1, 4) collate Latin1_General_CI_AS not in (N'[sp_', N'[xp_') set @pm = 1;
                           end
                           if @pm = 1 set @pj = N'null';
                           else begin if @d = N'[' or @d = N'"'
                           begin
                              if @d = N'[' set @e2 = N']'; else set @e2 = N'"';
                              set @pj = N'"'; set @k = @ps + 1;
                              while @k < @pe and @k <= @l and @k < @ps + 130
                              begin
                                 if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N'';
                                 if @d = @e2 begin set @k += 1; 
                                 if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N''; end      /* a doubled delimiter is one character of the name */
                                 if @d collate Latin1_General_BIN2 = N'"' or @d collate Latin1_General_BIN2 = N'\' set @pj += N'\' + @d;
                                 else if @d collate Latin1_General_BIN2 < N' ' set @pj += N' ';
                                 else set @pj += @d;
                                 set @k += 1;
                              end
                              set @pj += N'"';
                           end
                           else set @pj = N'"' + @pw + N'"'; end
                        end
                     end
                     if @emit = 1 set @rest += @pj + N',';
                     set @x += 1;
                  end
                  if @emit = 2 begin if @lvl = 0 set @use0 = @pj; else set @use1 = @pj; end
                  else
                  begin
                     set @rest += convert(nvarchar(11), @is + @b - 1) + N',';
                     if @lvl = 1 and @use1 <> N'null' set @rest += @use1 + N']'; else set @rest += @use0 + N']';
                     if @namePos = 1 set @kd = @nk; else set @kd = 3;
                     if @kd = 6 and @np = 1 and @sn > 0 and @tgt is null
                     begin                                                                       /* the target of UPDATE or DELETE may be an alias: listed when the statement ends, or with its table */
                        if @dl = 1 begin 
                        if @p1e - @is - 1 > 128 begin if @is + 1 > @wo and @is + 1 + 128 - 1 <= @we set @tgt = substring(@w, @is + 1 - @wo, 128); else set @tgt = convert(nvarchar(4000), substring(@t, @is + 1, 128)); end else begin if @is + 1 > @wo and @is + 1 + @p1e - @is - 1 - 1 <= @we set @tgt = substring(@w, @is + 1 - @wo, @p1e - @is - 1); else set @tgt = convert(nvarchar(4000), substring(@t, @is + 1, @p1e - @is - 1)); end end else set @tgt = @ident;
                        set @tgtRest = @rest;
                     end
                     else
                     begin
                        if @kd = 6 set @kd = 2;
                        if @sn > 0 begin set @onn += 1; set @k = @onn; end else begin set @x_onn += 1; set @k = @x_onn; end
                        if @rows = 1 begin set @row = N'[' + convert(nvarchar(11), @esn) + N',' + convert(nvarchar(11), @k) + N',' + convert(nvarchar(11), @kd) + N',' + @rest;
                        if @orl - @orf + len(@row) > 3900 begin set @orr += @orb; set @orb = N''; set @orf = @orl; end if @orl > 0 set @orb += N','; set @orb += @row; set @orl += len(@row) + 1; end
                        if @kd = 1 and @tgt is not null begin set @aliasExp = 1; set @lastRest = @rest; end
                     end
                  end
               end
               if @emit = 3 begin set @role = 0; set @sty = N'UPDATE STATISTICS'; set @fUpd = 0; set @nk = 4; end
               else
               begin
                  set @seqEnd = @sj - 1;
                  if @maskNames = 0 and @namePos in (1, 3) set @namePos = 0;
               end
            end
         end
         if @maskNames = 1 and @role > 0
         begin                                                                                   /* a name sequence with masked parts: roles by position; masked parts become ? */
            if @txt = 1 begin if @is > @seg begin begin if @ol + @xc - @ofl + @is - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @is - @seg > 3800 begin set @out += substring(@t, @seg, @is - @seg); set @ofl += @is - @seg; end else if @seg > @wo and @seg + @is - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @is - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @is - @seg)); set @ol += @is - @seg; end end end
            set @sysObj = 0;                                                                   /* objects of the sys and INFORMATION_SCHEMA schemas stay */
            if @role = 3 and @np >= 2 begin if @np = 2 set @ps = @p1s; else if @np = 3 set @ps = @p2s; else set @ps = @p3s; if @np = 2 set @pe = @p1e; else if @np = 3 set @pe = @p2e; else set @pe = @p3e; 
            if @pe >= @ps begin if @pe - @ps + 1 > 0 begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @hs = substring(@w, @ps - @wo, @pe - @ps + 1); else set @hs = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end else set @hs = N''; end
            if @pe >= @ps and @hs collate Latin1_General_CI_AS in (N'sys', N'[sys]', N'INFORMATION_SCHEMA', N'[INFORMATION_SCHEMA]') set @sysObj = 1; end
            if @role = 4 and @np >= 3 begin if @np = 3 set @ps = @p1s; else set @ps = @p2s; if @np = 3 set @pe = @p1e; else set @pe = @p2e; 
            if @pe >= @ps begin if @pe - @ps + 1 > 0 begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @hs = substring(@w, @ps - @wo, @pe - @ps + 1); else set @hs = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end else set @hs = N''; end
            if @pe >= @ps and @hs collate Latin1_General_CI_AS in (N'sys', N'[sys]', N'INFORMATION_SCHEMA', N'[INFORMATION_SCHEMA]') set @sysObj = 1; end
            if @role = 3 and @np >= 3 begin if @np = 3 set @ps = @p1s; else set @ps = @p2s; if @np = 3 set @pe = @p1e; else set @pe = @p2e; 
            if @pe >= @ps begin if @pe - @ps + 1 > 0 begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @hs = substring(@w, @ps - @wo, @pe - @ps + 1); else set @hs = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end else set @hs = N''; end
            if @pe >= @ps and @hs collate Latin1_General_CI_AS in (N'master', N'msdb', N'model', N'[master]', N'[msdb]', N'[model]') set @sysObj = 1; end   /* objects of the system databases stay */
            if @role = 4 and @np = 4 begin if @p1e - @p1s + 1 > 0 begin if @p1s > @wo and @p1s + @p1e - @p1s + 1 - 1 <= @we set @hs = substring(@w, @p1s - @wo, @p1e - @p1s + 1); else set @hs = convert(nvarchar(4000), substring(@t, @p1s, @p1e - @p1s + 1)); end else set @hs = N''; end
            if @role = 4 and @np = 4 and @hs collate Latin1_General_CI_AS in (N'master', N'msdb', N'model', N'[master]', N'[msdb]', N'[model]') set @sysObj = 1;
            set @x = 1;
            while @x <= @np
            begin
               if @x = 1 set @ps = @p1s; else if @x = 2 set @ps = @p2s; else if @x = 3 set @ps = @p3s; else set @ps = @p4s; if @x = 1 set @pe = @p1e; else if @x = 2 set @pe = @p2e; else if @x = 3 set @pe = @p3e; else set @pe = @p4e;
               if @pe >= @ps begin if @pe - @ps + 1 > 128 begin if @ps > @wo and @ps + 128 - 1 <= @we set @pw = substring(@w, @ps - @wo, 128); else set @pw = convert(nvarchar(4000), substring(@t, @ps, 128)); end else begin if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @pw = substring(@w, @ps - @wo, @pe - @ps + 1); else set @pw = convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); end end else set @pw = N'';
               if @role = 1
               begin
                  if @np - @x = 0 set @pr = 1;
                  else set @pr = 5;
               end
               else if @role = 3
               begin
                  if @np - @x = 0 set @pr = 3;
                  else if @np - @x = 1 set @pr = 2;
                  else if @np - @x = 2 set @pr = 1;
                  else set @pr = 5;
               end
               else
               begin
                  if @np - @x = 0 set @pr = 4;
                  else if @np - @x = 1 set @pr = 3;
                  else if @np - @x = 2 set @pr = 2;
                  else if @np - @x = 3 set @pr = 1;
                  else set @pr = 5;
               end           /* [database.][schema.][object.]column */
               if @pe < @ps set @pm = 0;
               else if substring(@pw, 1, 1) = N'$' set @pm = 0;
               else if @pr = 1 and @kDb = 0 and @pw collate Latin1_General_CI_AS not in (N'master', N'tempdb', N'msdb', N'model', N'[master]', N'[tempdb]', N'[msdb]', N'[model]') set @pm = 1;
               else if @pr = 2 and @kSch = 0 and @pw collate Latin1_General_CI_AS not in (N'dbo', N'sys', N'INFORMATION_SCHEMA', N'[dbo]', N'[sys]', N'[INFORMATION_SCHEMA]') set @pm = 1;
               else if @pr = 3 and @kObj = 0 and @sysObj = 0 and substring(@pw, 1, 3) collate Latin1_General_CI_AS not in (N'sp_', N'xp_') and substring(@pw, 1, 4) collate Latin1_General_CI_AS not in (N'[sp_', N'[xp_') set @pm = 1;
               else set @pm = 0;
               if @pm = 1
               begin if @txt = 1 begin
                  if substring(@pw, 1, 1) = N'[' begin set @ob += N'[?]'; set @ol += 3; end
                  else if substring(@pw, 1, 1) = N'"' begin if @rows = 1 begin set @ob += N'\"?\"'; set @xc += 2; end else set @ob += N'"?"'; set @ol += 3; end
                  else begin set @ob += N'?'; set @ol += 1; end
               end end
               else begin if @pe >= @ps
               begin
                  if substring(@pw, 1, 1) = N'[' or substring(@pw, 1, 1) = N'"'
                  begin                                                                          /* a delimited part is copied with the JSON escapes */
                     set @k = @ps;
                     while @txt = 1 and @k <= @pe and @k <= @l
                     begin
                        if @ol + @xc - @ofl > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @k >= @we and @we < @l begin set @wo = @k - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                        if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N'';
                        if @txt = 1 begin if @rows = 1 and (@d collate Latin1_General_BIN2 = N'"' or @d collate Latin1_General_BIN2 = N'\') begin set @ob += N'\' + @d; set @xc += 1; end
                        else if @d collate Latin1_General_BIN2 < N' ' set @ob += N' ';
                        else set @ob += @d;
                        set @ol += 1; end set @k += 1;
                     end
                  end
                  else begin if @txt = 1 begin begin if @ol + @xc - @ofl + @pe - @ps + 1 > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @pe - @ps + 1 > 3800 begin set @out += substring(@t, @ps, @pe - @ps + 1); set @ofl += @pe - @ps + 1; end else if @ps > @wo and @ps + @pe - @ps + 1 - 1 <= @we set @ob += substring(@w, @ps - @wo, @pe - @ps + 1); else set @ob += convert(nvarchar(4000), substring(@t, @ps, @pe - @ps + 1)); set @ol += @pe - @ps + 1; end end end
               end end
               if @txt = 1 begin if @x < @np begin set @ob += N'.'; set @ol += 1; end end
               set @x += 1;
            end
            set @seg = @sj; set @i = @sj - 1;
            set @prevKind = 1; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @byList = 0; set @nextCtx = 0;
            if @namePos in (1, 3) set @namePos = 0;
            if @inList = 1 set @listPure = 0;
            if @valMode = 2 set @rowPure = 0; else if @valMode in (1, 3) set @valMode = 0;
            set @seqDone = 1;
         end
         if @seqDone = 0 and @dl = 1
         begin                                                                                   /* a delimited identifier, kept */
            if @p1e > @l set @i = @l; else set @i = @p1e;
            if @pesc = 1
            begin                                                                                /* copied with the JSON escapes */
               if @txt = 1 begin if @is > @seg begin begin if @ol + @xc - @ofl + @is - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @is - @seg > 3800 begin set @out += substring(@t, @seg, @is - @seg); set @ofl += @is - @seg; end else if @seg > @wo and @seg + @is - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @is - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @is - @seg)); set @ol += @is - @seg; end end end
               set @k = @is;
               while @txt = 1 and @k <= @i
               begin
                  if @ol + @xc - @ofl > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @k >= @we and @we < @l begin set @wo = @k - 200; set @w = convert(nvarchar(4000), substring(@t, @wo + 1, 4000)); set @we = @wo + 4000; if @we > @l set @we = @l; end
                  if @k > @wo and @k <= @we set @d = substring(@w, @k - @wo, 1); else if @k >= 1 and @k <= @l set @d = convert(nvarchar(1), substring(@t, @k, 1)); else set @d = N'';
                  if @txt = 1 begin if @rows = 1 and (@d collate Latin1_General_BIN2 = N'"' or @d collate Latin1_General_BIN2 = N'\') begin set @ob += N'\' + @d; set @xc += 1; end
                  else if @d collate Latin1_General_BIN2 < N' ' set @ob += N' ';
                  else set @ob += @d;
                  set @ol += 1; end set @k += 1;
               end
               set @seg = @i + 1;
            end
            set @prevKind = 1; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @byList = 0; set @nextCtx = 0;
            if @inList = 1 set @listPure = 0;
            if @valMode = 2 set @rowPure = 0; else if @valMode in (1, 3) set @valMode = 0;
         end
         if @seqDone = 0 and @dl = 0
         begin                                                                                   /* a regular identifier, kept; some set the context of what follows */
         set @i = @je;
         if @afterSet = 1 and @c <> N'@' set @keepNext = 1; else set @keepNext = 0;                 /* set <option> n */
         set @nextCtx = 0; set @prevKw = 0; set @kwSet = 0; set @kwTop = 0; set @kwBy = 0; set @kwOrd = 0; set @kwAs = 0; set @kwName = 0; set @kwFrom = 0; set @kwUse = 0;
         if @wl between 2 and 16                                                                  /* keywords: dispatched on first letter and length before one collated comparison */
         begin
            if @c collate Latin1_General_BIN2 = N'a' or @c collate Latin1_General_BIN2 = N'A'
            begin
               if @wl = 2 begin if @ident collate Latin1_General_CI_AS = N'as' begin set @prevKw = 1; set @kwAs = 1; end end
               else if @wl = 3 begin if @ident collate Latin1_General_CI_AS in (N'and', N'all') set @prevKw = 1; else if @ident collate Latin1_General_CI_AS = N'asc' set @kwOrd = 1; end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'apply' begin set @kwName = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N'b' or @c collate Latin1_General_BIN2 = N'B'
            begin
               if @wl = 2 begin if @ident collate Latin1_General_CI_AS = N'by' begin set @kwBy = 1; set @prevKw = 1; end end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'binary' set @nextCtx = 1; end
               else if @wl = 7 begin if @ident collate Latin1_General_CI_AS = N'between' set @prevKw = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N'c' or @c collate Latin1_General_BIN2 = N'C'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'char' set @nextCtx = 1; else if @ident collate Latin1_General_CI_AS = N'case' set @prevKw = 1; end
               else if @wl = 7 begin if @ident collate Latin1_General_CI_AS = N'convert' set @nextCtx = 2; end
               else if @wl = 16 begin if @ident collate Latin1_General_CI_AS = N'convert_implicit' set @nextCtx = 2; end
            end
            else if @c collate Latin1_General_BIN2 = N'd' or @c collate Latin1_General_BIN2 = N'D'
            begin
               if @wl = 3 begin if @ident collate Latin1_General_CI_AS = N'dec' set @nextCtx = 1; end
               else if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'desc' set @kwOrd = 1; end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'delete' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 7 begin if @ident collate Latin1_General_CI_AS = N'decimal' set @nextCtx = 1; else if @ident collate Latin1_General_CI_AS = N'default' set @prevKw = 1; end
               else if @wl = 8 begin if @ident collate Latin1_General_CI_AS = N'distinct' set @prevKw = 1; end
               else if @wl = 9 begin if @ident collate Latin1_General_CI_AS = N'datetime2' set @nextCtx = 1; end
               else if @wl = 14 begin if @ident collate Latin1_General_CI_AS = N'datetimeoffset' set @nextCtx = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N'e' or @c collate Latin1_General_BIN2 = N'E'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'else' set @prevKw = 1; else if @ident collate Latin1_General_CI_AS = N'exec' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 7 begin if @ident collate Latin1_General_CI_AS = N'execute' begin set @kwName = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N'f' or @c collate Latin1_General_BIN2 = N'F'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'from' begin set @kwName = 1; set @kwFrom = 1; set @prevKw = 1; end end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'float' set @nextCtx = 1; end
               else if @wl = 8 begin if @ident collate Latin1_General_CI_AS = N'function' begin set @kwName = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N'h' or @c collate Latin1_General_BIN2 = N'H'
            begin
               if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'having' set @prevKw = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N'i' or @c collate Latin1_General_BIN2 = N'I'
            begin
               if @wl = 2 begin if @ident collate Latin1_General_CI_AS = N'in' begin set @nextCtx = 4; set @prevKw = 1; end else if @ident collate Latin1_General_CI_AS = N'is' set @prevKw = 1; end
               else if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'into' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'index' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'insert' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 8 begin if @ident collate Latin1_General_CI_AS = N'identity' set @nextCtx = 3; end
            end
            else if @c collate Latin1_General_BIN2 = N'j' or @c collate Latin1_General_BIN2 = N'J'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'join' begin set @kwName = 1; set @kwFrom = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N'm' or @c collate Latin1_General_BIN2 = N'M'
            begin
               if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'merge' begin set @kwName = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N'l' or @c collate Latin1_General_BIN2 = N'L'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'like' set @prevKw = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N'n' or @c collate Latin1_General_BIN2 = N'N'
            begin
               if @wl = 3 begin if @ident collate Latin1_General_CI_AS = N'not' set @prevKw = 1; end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'nchar' set @nextCtx = 1; end
               else if @wl = 7 begin if @ident collate Latin1_General_CI_AS = N'numeric' set @nextCtx = 1; end
               else if @wl = 8 begin if @ident collate Latin1_General_CI_AS = N'nvarchar' set @nextCtx = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N'o' or @c collate Latin1_General_BIN2 = N'O'
            begin
               if @wl = 2 begin if @ident collate Latin1_General_CI_AS in (N'or', N'on') set @prevKw = 1; if @afterIndex = 1 and @ident collate Latin1_General_CI_AS = N'on' set @kwName = 1; end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'option' set @nextCtx = 3; else if @ident collate Latin1_General_CI_AS = N'output' set @prevKw = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N'p' or @c collate Latin1_General_BIN2 = N'P'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'proc' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'print' set @prevKw = 1; end
               else if @wl = 9 begin if @ident collate Latin1_General_CI_AS = N'procedure' begin set @kwName = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N'r' or @c collate Latin1_General_BIN2 = N'R'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'real' set @nextCtx = 1; end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'return' set @prevKw = 1; end
               else if @wl = 9 begin if @ident collate Latin1_General_CI_AS = N'raiserror' set @nextCtx = 3; end
               else if @wl = 10 begin if @ident collate Latin1_General_CI_AS = N'references' begin set @kwName = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N's' or @c collate Latin1_General_BIN2 = N'S'
            begin
               if @wl = 3 begin if @ident collate Latin1_General_CI_AS = N'set' begin set @kwSet = 1; set @prevKw = 1; end end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'select' set @prevKw = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N't' or @c collate Latin1_General_BIN2 = N'T'
            begin
               if @wl = 3 begin if @ident collate Latin1_General_CI_AS = N'top' begin set @kwTop = 1; set @prevKw = 1; end end
               else if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'time' set @nextCtx = 1; else if @ident collate Latin1_General_CI_AS = N'then' set @prevKw = 1; end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'table' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 7 begin if @ident collate Latin1_General_CI_AS = N'trigger' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 8 begin if @ident collate Latin1_General_CI_AS = N'truncate' set @prevKw = 1; end
               else if @wl = 11 begin if @ident collate Latin1_General_CI_AS = N'try_convert' set @nextCtx = 2; end
            end
            else if @c collate Latin1_General_BIN2 = N'u' or @c collate Latin1_General_BIN2 = N'U'
            begin
               if @wl = 3 begin if @ident collate Latin1_General_CI_AS = N'use' begin set @kwUse = 1; set @prevKw = 1; end end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'union' set @prevKw = 1; else if @ident collate Latin1_General_CI_AS = N'using' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'update' begin set @kwName = 1; set @prevKw = 1; end end
            end
            else if @c collate Latin1_General_BIN2 = N'v' or @c collate Latin1_General_BIN2 = N'V'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'view' begin set @kwName = 1; set @prevKw = 1; end end
               else if @wl = 6 begin if @ident collate Latin1_General_CI_AS = N'values' begin set @nextCtx = 5; set @prevKw = 1; end end
               else if @wl = 7 begin if @ident collate Latin1_General_CI_AS = N'varchar' set @nextCtx = 1; end
               else if @wl = 9 begin if @ident collate Latin1_General_CI_AS = N'varbinary' set @nextCtx = 1; end
            end
            else if @c collate Latin1_General_BIN2 = N'w' or @c collate Latin1_General_BIN2 = N'W'
            begin
               if @wl = 4 begin if @ident collate Latin1_General_CI_AS = N'when' set @prevKw = 1; end
               else if @wl = 5 begin if @ident collate Latin1_General_CI_AS = N'where' set @prevKw = 1; end
            end
         end
         set @afterSet = @kwSet; set @afterTop = @kwTop;
         if @prevKw = 1 and @kwAs = 0 begin set @namePos = 0; set @fromList = 0; end
         if @kwName = 1 set @namePos = 1; if @kwFrom = 1 begin set @fromList = 1; set @fromPq = @pq; end if @kwUse = 1 set @namePos = 3;
         if @kwName = 1 and @wl = 5 and @ident collate Latin1_General_CI_AS = N'index' set @afterIndex = 1; else if @kwName = 1 or (@prevKw = 1 and @kwAs = 0) set @afterIndex = 0;
         if @kwBy = 1 set @byList = 1; else if @byList = 1 and @kwOrd = 0 set @byList = 0;
         set @prevKind = 1;
         if @inList = 1 set @listPure = 0;
         if @valMode = 2 set @rowPure = 0; else if @valMode in (1, 3) set @valMode = 0;
         /* the kind of reference of the name that follows: 1 read, 2 write, 3 execute, 4 ddl, 5 none, 6 the target of UPDATE or DELETE */
         if @kwName = 1
            begin if @sk = 75
            begin
               if @ptk = 4 or (@sc = 4 and @onn = 0 and @tgt is null) set @nk = 6;
               else set @nk = 1;
            end
            else if @sk = 73 or @sk in (2, 5) set @nk = 2;
            else if @sk in (3, 4) set @nk = 6;
            else if @sk = 6 set @nk = 3;
            else if @sk = 66 set @nk = 4;
            else if @wl = 5 and @ident collate Latin1_General_CI_AS = N'index' set @nk = 5;
            else if @wl in (4, 5) and @ident collate Latin1_General_CI_AS in (N'join', N'apply', N'using') set @nk = 1;
            else if @wl = 10 set @nk = 4;
            else if @ptk in (15, 16, 17, 18) set @nk = 4;
            else set @nk = 5; end
         if @sk > 0
         begin
            if @sc in (31, 32, 33, 36, 39, 40) set @namePos = 0;                                   /* GRANT, DENY, REVOKE, FETCH, BACKUP, RESTORE: FROM names no object */
            else if @sk = 67 and @ptk = 6 begin set @namePos = 0; if @sty = N'EXECUTE' set @sty = N'EXECUTE AS'; end
            else if @sk = 3 and @ptk = 64 set @namePos = 0;                                         /* FOR UPDATE */
            else if @sk in (3, 4) and @ptk = 66 and @sc in (15, 16) set @namePos = 0;              /* ON UPDATE, ON DELETE */
            else if @sk = 66 and @hdr = 1 and @sty collate Latin1_General_BIN2 in (N'CREATE TRIGGER', N'ALTER TRIGGER') begin set @namePos = 1; set @nk = 4; end
            else if @sk = 64 set @fromList = 0;                                                     /* FOR XML, FOR JSON */
         end
         end
      end
      else begin
         if @c = N'-' begin if @i + 2 > @wo and @i + 2 <= @we set @h1 = substring(@w, @i + 2 - @wo, 1); else if @i + 2 >= 1 and @i + 2 <= @l set @h1 = convert(nvarchar(1), substring(@t, @i + 2, 1)); else set @h1 = N''; end
         if @c = N'-' and (@d collate Latin1_General_BIN2 between N'0' and N'9' or (@d = N'.' and @h1 collate Latin1_General_BIN2 between N'0' and N'9')) and (@prevKind in (0, 4) or (@prevKind = 1 and @prevKw = 1))
         begin                                                                                      /* a unary sign: absorbed into the ? that follows, unless the number is kept */
            if @keepNext = 1 or @afterTop = 1 or @byList = 1 set @keep = 1; else set @keep = 0;
            if @cn >= 1 and (@ck1 in (1, 3) or (@ck1 = 2 and @cd1 = @pd and @ca1 >= 2)) set @keep = 1;
            if @cn >= 2 and (@ck2 in (1, 3) or (@ck2 = 2 and @cd2 = @pd and @ca2 >= 2)) set @keep = 1;
            if @cn >= 3 and (@ck3 in (1, 3) or (@ck3 = 2 and @cd3 = @pd and @ca3 >= 2)) set @keep = 1;
            if @keep = 0 begin if @txt = 1 begin if @i > @seg begin begin if @ol + @xc - @ofl + @i - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @i - @seg > 3800 begin set @out += substring(@t, @seg, @i - @seg); set @ofl += @i - @seg; end else if @seg > @wo and @seg + @i - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @i - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @i - @seg)); set @ol += @i - @seg; end end end set @seg = @i + 1; end
            set @prevKind = 4;
         end
         else begin if @c = N'('
         begin
            set @pd += 1; set @pq += 1; set @aliasExp = 0;
            if @nextCtx in (1, 2, 3)
            begin
               if @cn = 0 begin set @ck1 = @nextCtx; set @cd1 = @pd; set @ca1 = 0; set @cn = 1; end
               else if @cn = 1 begin set @ck2 = @nextCtx; set @cd2 = @pd; set @ca2 = 0; set @cn = 2; end
               else if @cn = 2 begin set @ck3 = @nextCtx; set @cd3 = @pd; set @ca3 = 0; set @cn = 3; end
            end
            else begin if @nextCtx = 4 and @inList = 0                                                     /* in ( : a list of values collapses to (?) */
            begin
               if @txt = 1 begin if @i + 1 > @seg begin begin if @ol + @xc - @ofl + @i + 1 - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @i + 1 - @seg > 3800 begin set @out += substring(@t, @seg, @i + 1 - @seg); set @ofl += @i + 1 - @seg; end else if @seg > @wo and @seg + @i + 1 - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @i + 1 - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @i + 1 - @seg)); set @ol += @i + 1 - @seg; end end end
               set @seg = @i + 1; if @txt = 1 begin set @listPos = @ofl + len(@ob + N'.') - 1; set @listOl = @ol; set @listXc = @xc; end set @inList = 1; set @listDepth = @pd; set @listCnt = 0; set @listPure = 1; set @listKind = 0;
            end
            else begin if @nextCtx = 5 or @valMode = 1                                                     /* values ( : a row; repeated value-only rows collapse */
            begin
               if @txt = 1 begin if @i > @seg begin begin if @ol + @xc - @ofl + @i - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @i - @seg > 3800 begin set @out += substring(@t, @seg, @i - @seg); set @ofl += @i - @seg; end else if @seg > @wo and @seg + @i - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @i - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @i - @seg)); set @ol += @i - @seg; end end end
               set @seg = @i;
               if @nextCtx = 5 set @valRows = 0;
               set @valRows += 1; set @valMode = 2; set @rowDepth = @pd; set @rowPure = 1;
            end
            else
            begin
               if @inList = 1 set @listPure = 0;
               if @valMode = 2 set @rowPure = 0; else if @valMode = 3 set @valMode = 0;
            end end end
            set @nextCtx = 0; set @prevKind = 4; set @prevKw = 0; set @keepNext = 0; set @afterSet = 0; set @namePos = 0;
         end
         else begin if @c = N')'
         begin
            if (@cn = 1 and @cd1 = @pd) or (@cn = 2 and @cd2 = @pd) or (@cn = 3 and @cd3 = @pd) set @cn -= 1;
            if @inList = 1 and @pd = @listDepth
            begin
               if @listPure = 1 and @listCnt >= 2
               begin
                  if @txt = 1 begin if @listPos >= @ofl set @ob = substring(@ob, 1, @listPos - @ofl); else begin set @out = substring(@out, 1, @listPos); set @ob = N''; set @ofl = @listPos; end
                  if @listKind = 2 begin set @ob += N'''' + @rp + N''''; set @ol = @listOl + @rl + 2; end else begin set @ob += @rp; set @ol = @listOl + @rl; end
                  set @xc = @listXc + @rx; end set @seg = @i;
               end
               set @inList = 0;
            end
            if @valMode = 2 and @pd = @rowDepth
            begin
               if @txt = 1 begin if @i + 1 > @seg begin begin if @ol + @xc - @ofl + @i + 1 - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @i + 1 - @seg > 3800 begin set @out += substring(@t, @seg, @i + 1 - @seg); set @ofl += @i + 1 - @seg; end else if @seg > @wo and @seg + @i + 1 - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @i + 1 - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @i + 1 - @seg)); set @ol += @i + 1 - @seg; end end end
               set @seg = @i + 1;
               if @rowPure = 1
               begin
                  if @txt = 1 begin if @valRows = 1 begin set @valEnd = @ofl + len(@ob + N'.') - 1; set @valOl = @ol; set @valXc = @xc; end
                  else begin if @valEnd >= @ofl set @ob = substring(@ob, 1, @valEnd - @ofl); else begin set @out = substring(@out, 1, @valEnd); set @ob = N''; set @ofl = @valEnd; end set @ol = @valOl; set @xc = @valXc; end end
                  set @valMode = 3;
               end
               else set @valMode = 0;
            end
            else if @valMode in (1, 3) set @valMode = 0;
            set @pd -= 1; if @pd < 0 set @pd = 0;
            set @pq -= 1; if @pq < 0 set @pq = 0; set @aliasExp = 0;
            set @prevKind = 3; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @byList = 0; set @nextCtx = 0;
         end
         else begin if @c = N','
         begin
            if @cn = 1 and @ck1 = 2 and @cd1 = @pd set @ca1 += 1;
            else if @cn = 2 and @ck2 = 2 and @cd2 = @pd set @ca2 += 1;
            else if @cn = 3 and @ck3 = 2 and @cd3 = @pd set @ca3 += 1;
            if @valMode = 3 and @pd = @rowDepth - 1 set @valMode = 1; else if @valMode = 3 set @valMode = 0;
            set @prevKind = 4; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @nextCtx = 0;
            if @fromList = 1 and @pq = @fromPq set @namePos = 1;
            set @aliasExp = 0; if @fCte = 1 and @pq <= 0 set @cteExp = 1;
         end
         else
         begin                                                                                      /* other punctuation, kept */
            if @c = N';' and @pq <= 0 begin set @rq = 1; set @ptk = 90; set @wsHit = 1; set @namePos = 0; set @fromList = 0; set @afterIndex = 0; end   /* the statement ends */
            else begin if @rows = 1 and @txt = 1 and @c collate Latin1_General_BIN2 = N'\'
            begin
               if @txt = 1 begin if @i > @seg begin begin if @ol + @xc - @ofl + @i - @seg > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @i - @seg > 3800 begin set @out += substring(@t, @seg, @i - @seg); set @ofl += @i - @seg; end else if @seg > @wo and @seg + @i - @seg - 1 <= @we set @ob += substring(@w, @seg - @wo, @i - @seg); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @i - @seg)); set @ol += @i - @seg; end end
               set @ob += N'\\'; set @ol += 1; set @xc += 1; end set @seg = @i + 1;
            end end
            if @inList = 1 and @pd >= @listDepth set @listPure = 0;
            if @valMode = 2 set @rowPure = 0; else if @valMode in (1, 3) set @valMode = 0;
            set @prevKind = 4; set @prevKw = 0; set @afterTop = 0; set @keepNext = 0; set @afterSet = 0; set @byList = 0; set @nextCtx = 0;
         end end end end
      end end end end end
      /* the end of the token: the last token of the statement, and the token before the next one */
      if @trk = 0 or @wsHit = 1 set @wsHit = 0;
      else
      begin
         if @rq = 0 and not (@depth = 0 and @lvl = 1) begin set @le = @i; set @leo = @ol + @i + 1 - @seg; end
         set @ptk = @tk; set @tk = 0; set @aliasOK = 0;
         if @litFirst > 0 set @litFirst -= 1;
      end
      end
      else if @fin = 0
      begin                                                                                      /* the end of the batch: the open statements end */
         set @fin = 1; set @rq = 1;
         if @inVal = 1 begin set @le = @l - 1; set @leo = @ol; end                               /* the batch ends inside a literal: the statements reach to its end */
         if @lvl = 1 begin set @x_le = @l - 1; if @inVal = 0 and @seg <= @l set @x_leo = @ol + @l - @seg; else set @x_leo = @ol; end
      end
      else set @fin = 2;
   end
   if @txt = 1 begin if @inVal = 0 and @seg <= @l begin begin if @ol + @xc - @ofl + @l - @seg + 1 > 3800 begin set @out += @ob; set @ofl += len(@ob + N'.') - 1; set @ob = N''; end if @l - @seg + 1 > 3800 begin set @out += substring(@t, @seg, @l - @seg + 1); set @ofl += @l - @seg + 1; end else if @seg > @wo and @seg + @l - @seg + 1 - 1 <= @we set @ob += substring(@w, @seg - @wo, @l - @seg + 1); else set @ob += convert(nvarchar(4000), substring(@t, @seg, @l - @seg + 1)); set @ol += @l - @seg + 1; end end end
   if @rows = 0 return rtrim(@out + @ob);
   return convert(nvarchar(max), N'{"t":"') + rtrim(@out + @ob) + N'","s":[' + @sr + @srb + N'],"o":[' + @orr + @orb + N']}';
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.fnParseSQLJson_Interp';
/*[[ SqlBLT.fnParseSQL ]]
/* SqlBLT.fnParseSQL
   The statements of a T-SQL batch and the objects each statement references. One row per statement (object_no = 0) and one
   row per referenced object (object_no = 1 to n), keyed by statement_no and object_no.
     @batch                the T-SQL text
     @conn_db              the database the batch ran in, or NULL; returned as context_database unless the batch names one with USE
     @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames
                           1 = names stay; 0 = database, schema or object names become ? in the text and NULL in the rows
     @Deparameterise       1 (default) = statement_text is de-parameterised; 0 = statement_text is the statement as written in
                           @batch, and the parser writes no de-parameterised text
     @ReplaceParamChar     the text that replaces a literal in statement_text, up to 32 characters (default ?)
   Statement rows: statement_type, statement_level (0 = the batch, n = inside n string literals), parent_statement_no (the
   statement of the batch whose string literal holds this statement), statement_start and statement_length (characters in
   @batch), statement_text.
   Object rows: reference_kind (read, write, execute, ddl), server_name, database_name, schema_name, object_name as written
   (delimiters removed, NULL when not written), object_start (character in @batch).
   context_database: the database unqualified names resolve in.
   The function reads the natively compiled parser SqlBLT.fnParseSQLJson_InMem when it exists and the interpreted parser
   SqlBLT.fnParseSQLJson_Interp otherwise. SqlBLT does not call this function: it is there for whoever wants the statements and
   the objects of a text. It reads JSON, so it is created only in a database of compatibility level 130 or higher. */
create function SqlBLT.fnParseSQL (@batch nvarchar(max), @conn_db sysname, @KeepDatabaseNames bit, @KeepSchemaNames bit, @KeepObjectNames bit, @Deparameterise bit = 1, @ReplaceParamChar nvarchar(32) = N'?')
returns @r table (statement_no int not null, object_no int not null, statement_type varchar(40) null, statement_level tinyint null, parent_statement_no int null, statement_start int null, statement_length int null
                , statement_text nvarchar(max) null, reference_kind varchar(7) null, server_name nvarchar(128) null, database_name nvarchar(128) null, schema_name nvarchar(128) null, object_name nvarchar(128) null
                , object_start int null, context_database nvarchar(128) null, primary key (statement_no, object_no))
as
begin
   /* the parser's result: from the natively compiled parser when it is installed, from the interpreted one otherwise */
   declare @json nvarchar(max);
   if object_id('SqlBLT.fnParseSQLJson_InMem', 'FN') is not null set @json = SqlBLT.fnParseSQLJson_InMem(@batch, @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, 1, @Deparameterise, @ReplaceParamChar);
   else set @json = SqlBLT.fnParseSQLJson_Interp(@batch, @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, 1, @Deparameterise, @ReplaceParamChar);
   insert @r (statement_no, object_no, statement_type, statement_level, parent_statement_no, statement_start, statement_length, statement_text, reference_kind, server_name, database_name, schema_name, object_name, object_start, context_database)
   select r.statement_no, r.object_no, r.statement_type, r.statement_level, r.parent_statement_no, r.statement_start, r.statement_length
        , statement_text = case when r.object_no <> 0 then null
                                when @Deparameterise = 0 then substring(@batch, r.statement_start, r.statement_length)
                                else substring(a.t, r.text_start, r.text_length) end
        , r.reference_kind, r.server_name, r.database_name, r.schema_name, r.object_name, r.object_start
        , context_database = isnull(r.use_database, @conn_db)
   from   openjson(@json)
          with (t nvarchar(max) '$.t', s nvarchar(max) '$.s' as json, o nvarchar(max) '$.o' as json) a
   cross apply (
          select statement_no = s.sn, object_no = 0, statement_type = s.ty, statement_level = s.lv, parent_statement_no = nullif(s.pa, 0), statement_start = s.ss, statement_length = s.sl, text_start = s.os, text_length = s.ol
               , reference_kind = convert(varchar(7), null), server_name = convert(nvarchar(128), null), database_name = convert(nvarchar(128), null), schema_name = convert(nvarchar(128), null), object_name = convert(nvarchar(128), null)
               , object_start = convert(int, null), use_database = s.ub
          from   openjson(a.s) with (sn int '$[0]', lv tinyint '$[1]', pa int '$[2]', ty varchar(40) '$[3]', ss int '$[4]', sl int '$[5]', os int '$[6]', ol int '$[7]', ub nvarchar(128) '$[8]') s
          union all
          select o.sn, o.obn, null, null, null, null, null, null, null
               , convert(varchar(7), case o.kd when 1 then 'read' when 2 then 'write' when 3 then 'execute' else 'ddl' end), o.srv, o.db, o.sch, o.obj, o.pos, o.ub
          from   openjson(a.o) with (sn int '$[0]', obn int '$[1]', kd tinyint '$[2]', srv nvarchar(128) '$[3]', db nvarchar(128) '$[4]', sch nvarchar(128) '$[5]', obj nvarchar(128) '$[6]', pos int '$[7]', ub nvarchar(128) '$[8]') o
          ) r;
   return;
end
]]*/
if (select compatibility_level from sys.databases where database_id = db_id()) >= 130 exec #sqlblt_run @sqlblt_batch, N'SqlBLT.fnParseSQL';
else print N'SqlBLT setup: SqlBLT.fnParseSQL not created: it reads JSON, which needs database compatibility level 130 or higher. SqlBLT does not call it.';
/*[[ SqlBLT.fnParseQPlan_Interp ]]
/* SqlBLT.fnParseQPlan_Interp (and, created from this definition below, SqlBLT.fnParseQPlan_InMem)
   Parsed form of a showplan XML text: compile, statistics, memory and hardware minutiae removed, the warnings of the query
   optimizer, the plan guide, UsePlan, NonParallelPlanReason and CardinalityEstimationModelVersion removed (SqlBLT.Collect logs
   them as the attributes of the plan), required estimates set to 0, literals masked by the SQL parser, generated names masked;
   shape and operators kept. Options: statement text 0 removed,
   1 original, 2 parsed; database, schema and object names kept or masked; missing indexes removed or kept.
   Written in the subset of T-SQL that native compilation accepts from SQL Server 2016 (no CASE). The text is read character by
   character through a 4,000-character window variable refilled from the LOB as the scan advances (a native read from a
   4,000-character variable costs a seventeenth of a read from the LOB parameter); attribute values are handled in
   4,000-character variables, a value longer than 3,900 characters in pieces cut at the last comma of the lowest nesting depth
   outside quotes and brackets; literals go to the SQL parser of the same kind, interpreted or natively compiled, which returns
   their text alone; the output is written through a 4,000-character buffer. */
create function SqlBLT.fnParseQPlan_Interp (@qplan nvarchar(max), @StatementText tinyint, @KeepDatabaseNames bit, @KeepSchemaNames bit, @KeepObjectNames bit, @KeepMissingIndexes bit) returns nvarchar(max) with schemabinding
as
begin
   if @qplan is null return null;
   declare @l int = len(@qplan + N'.') - 1, @i int = 1, @j int, @k int, @p int, @q int, @n int, @c nchar(1), @d nchar(1)
         , @w nvarchar(4000), @wb int = 1, @we int;
   set @w = substring(@qplan, 1, 4000); set @we = len(@w + N'.') - 1;
   /* showplan XML only: the root element is ShowPlanXML, after an optional declaration; anything else is returned unchanged */
   while @i <= @l and @i <= @we and substring(@w, @i, 1) collate Latin1_General_BIN2 <= N' ' set @i += 1;
   if substring(@w, @i, 2) = N'<?'
   begin
      set @i += 2;
      while @i <= @l and @i <= @we and substring(@w, @i, 2) <> N'?>' set @i += 1;
      set @i += 2;
      while @i <= @l and @i <= @we and substring(@w, @i, 1) collate Latin1_General_BIN2 <= N' ' set @i += 1;
   end
   if substring(@w, @i, 12) collate Latin1_General_BIN2 <> N'<ShowPlanXML' return @qplan;
   declare @out nvarchar(max) = N'', @b nvarchar(4000) = N'', @g nvarchar(4000), @seg int = 1, @bad bit = 0
         , @name nvarchar(128), @an nvarchar(128), @vs int, @ve int, @ws int, @qc nchar(1), @selfClose bit, @changed bit, @code int
         , @v nvarchar(4000), @u nvarchar(4000), @x nvarchar(4000), @m nvarchar(4000), @e nvarchar(8), @h varchar(8)
         , @ps int, @pe int, @pl int, @cut int, @c0 int, @c1 int, @c2 int, @c3 int, @depth int, @inq bit, @inb bit, @lit bit
         , @delName nvarchar(128) = N'', @delDepth int = 0, @inTop int = 0, @hexLower int = -1, @found bit, @stop bit
         , @dbList nvarchar(4000) = N'|', @dbCount int = 0, @nm nvarchar(128), @nl int, @nmPos int, @lastSch nvarchar(128) = N'', @lastDb nvarchar(128) = N'', @nr int
         , @cr nchar(1), @lf nchar(1), @tab nchar(1) = N'	', @crlf nchar(2) = N'
';   /* the line break inside the literal is CR LF */
   set @cr = substring(@crlf, 1, 1); set @lf = substring(@crlf, 2, 1);

   /* names to mask, when an option says so: every bracketed Database, Schema, Table and Index attribute value, each once;
      system databases and schemas, objects of the sys and INFORMATION_SCHEMA schemas and of the system databases, and sp_ and xp_ names stay */
   if @KeepDatabaseNames = 0 or @KeepSchemaNames = 0 or @KeepObjectNames = 0
   begin
      set @j = 2;
      while @j <= @l
      begin
         if @j - 1 < @wb or @j + 11 > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
         set @c = substring(@w, @j - @wb + 1, 1); set @nr = 0;
         if substring(@w, @j - @wb, 1) = N' '
         begin
            if @c = N'D' and substring(@w, @j - @wb + 1, 11) collate Latin1_General_BIN2 = N'Database="[' begin set @nr = 1; set @p = @j + 11; end
            else if @c = N'S' and substring(@w, @j - @wb + 1, 9) collate Latin1_General_BIN2 = N'Schema="[' begin set @nr = 2; set @p = @j + 9; end
            else if @c = N'T' and substring(@w, @j - @wb + 1, 8) collate Latin1_General_BIN2 = N'Table="[' begin set @nr = 3; set @p = @j + 8; end
            else if @c = N'I' and substring(@w, @j - @wb + 1, 8) collate Latin1_General_BIN2 = N'Index="[' begin set @nr = 3; set @p = @j + 8; end
         end
         if @nr > 0
         begin
            set @k = @p;
            set @stop = 0;
            while @k <= @l and @stop = 0
            begin
               if @k < @wb or @k > @we begin if @k > 200 set @wb = @k - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
               set @c = substring(@w, @k - @wb + 1, 1);
               if @c = N']' or @c = N'"' set @stop = 1; else set @k += 1;
            end
            if @k > @p and @c = N']' and @k - @p <= 128 and @k <= @l
            begin
               if @p < @wb begin if @p > 200 set @wb = @p - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
               set @nm = substring(@w, @p - @wb + 1, @k - @p); set @nl = @k - @p; set @found = 0; set @q = 1;
               if @nr = 1 set @lastDb = @nm;
               if @nr = 2 set @lastSch = @nm;
               if @nr = 1 and (@KeepDatabaseNames = 1 or @nm collate Latin1_General_CI_AS in (N'master', N'tempdb', N'msdb', N'model')) set @found = 1;                /* not a name to mask: nothing is added */
               if @nr = 2 and (@KeepSchemaNames = 1 or @nm collate Latin1_General_CI_AS in (N'dbo', N'sys', N'INFORMATION_SCHEMA')) set @found = 1;
               if @nr = 3 and (@KeepObjectNames = 1 or @lastSch collate Latin1_General_CI_AS in (N'sys', N'INFORMATION_SCHEMA') or @lastDb collate Latin1_General_CI_AS in (N'master', N'msdb', N'model') or substring(@nm, 1, 3) collate Latin1_General_CI_AS in (N'sp_', N'xp_')) set @found = 1;
               while @q <= len(@dbList) - @nl - 1 and @found = 0
               begin
                  if substring(@dbList, @q, @nl + 2) collate Latin1_General_BIN2 = N'|' + @nm + N'|' set @found = 1;
                  set @q += 1;
               end
               if @found = 0 and len(@dbList) + @nl + 1 <= 4000 begin set @dbList += @nm + N'|'; set @dbCount += 1; end
            end
            set @j = @k;
         end
         set @j += 1;
      end
   end

   set @i = 1; set @wb = 1; set @w = substring(@qplan, 1, 4000); set @we = len(@w + N'.') - 1;
   while @i <= @l and @bad = 0
   begin
      set @stop = 0;
      while @i <= @l and @stop = 0                                                                /* text between tags is copied as it is */
      begin
         if @i > @we begin if @i > 200 set @wb = @i - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
         if substring(@w, @i - @wb + 1, 1) = N'<' set @stop = 1; else set @i += 1;
      end
      if @i <= @l
      begin
         if @i + 12 > @we begin if @i > 200 set @wb = @i - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
         set @c = substring(@w, @i - @wb + 2, 1);
         if @c = N'/'                                                                              /* end tag */
         begin
            set @j = @i + 2;
            set @stop = 0;
            while @j <= @l and @stop = 0
            begin
               if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
               if substring(@w, @j - @wb + 1, 1) = N'>' set @stop = 1; else set @j += 1;
            end
            if @i + 2 < @wb begin if @i > 200 set @wb = @i - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
            if @j - @i - 2 > 128 set @name = substring(@w, @i + 2 - @wb + 1, 128); else set @name = substring(@w, @i + 2 - @wb + 1, @j - @i - 2);
            if @delName <> N''
            begin
               if @name collate Latin1_General_BIN2 = @delName
               begin
                  set @delDepth -= 1;
                  if @delDepth = 0 begin set @delName = N''; set @seg = @j + 1; end
               end
            end
            else if @inTop > 0 and @name collate Latin1_General_BIN2 = N'TopExpression' set @inTop -= 1;
            set @i = @j + 1;
         end
         else if @c = N'?' or @c = N'!'                                                            /* declaration, instruction or comment: copied */
         begin
            set @j = @i + 2;
            set @stop = 0;
            while @j <= @l and @stop = 0
            begin
               if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
               if substring(@w, @j - @wb + 1, 1) = N'>' set @stop = 1; else set @j += 1;
            end
            set @i = @j + 1;
         end
         else                                                                                      /* start tag */
         begin
            set @j = @i + 1;
            set @stop = 0;
            while @j <= @l and @stop = 0
            begin
               if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
               set @c = substring(@w, @j - @wb + 1, 1);
               if @c collate Latin1_General_BIN2 <= N' ' or @c = N'>' or @c = N'/' set @stop = 1; else set @j += 1;
            end
            if @i + 1 < @wb begin if @i > 200 set @wb = @i - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
            if @j - @i - 1 > 128 set @name = substring(@w, @i + 1 - @wb + 1, 128); else set @name = substring(@w, @i + 1 - @wb + 1, @j - @i - 1);
            if @delName = N''
               and (@name collate Latin1_General_BIN2 in (N'OptimizerStatsUsage', N'OptimizerHardwareDependentProperties', N'MemoryGrantInfo', N'MemoryFractions', N'TraceFlags', N'WaitStats', N'QueryTimeStats', N'RunTimeInformation', N'RunTimePartitionSummary', N'Warnings', N'UnmatchedIndexes')
                    or (@KeepMissingIndexes = 0 and @name collate Latin1_General_BIN2 = N'MissingIndexes'))
            begin                                                                                  /* a deleted element starts: what precedes it is kept */
               if @i > @seg
               begin
                  if @i - @seg > 4000 set @g = substring(@qplan, @seg, 4000); else set @g = substring(@qplan, @seg, @i - @seg);
                  if @i - @seg > 4000 begin set @out += @b + substring(@qplan, @seg, @i - @seg); set @b = N''; end
                  else if len(@b + N'.') - 1 + @i - @seg <= 4000 set @b += @g;
                  else begin set @out += @b; set @b = @g; end
               end
               set @seg = @i; set @delName = @name; set @delDepth = 0;
            end
            set @selfClose = 0;
            set @stop = 0;
            while @j <= @l and @selfClose = 0 and @bad = 0 and @stop = 0                           /* attributes */
            begin
               if @j + 1 > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
               if substring(@w, @j - @wb + 1, 1) = N'>' set @stop = 1;
               else
               begin
               set @ws = @j;
               set @found = 0;
               while @j <= @l and @found = 0
               begin
                  if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                  if substring(@w, @j - @wb + 1, 1) collate Latin1_General_BIN2 > N' ' set @found = 1; else set @j += 1;
               end
               if @j + 1 > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
               set @c = substring(@w, @j - @wb + 1, 1);
               if @c = N'/' and substring(@w, @j - @wb + 2, 1) = N'>' set @selfClose = 1;
               else if @c = N'>' set @j = @j;
               else
               begin
                  set @p = @j;
                  set @found = 0;
                  while @j <= @l and @found = 0
                  begin
                     if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                     set @c = substring(@w, @j - @wb + 1, 1);
                     if @c = N'=' or @c = N'>' or @c collate Latin1_General_BIN2 <= N' ' set @found = 1; else set @j += 1;
                  end
                  if @p < @wb begin if @p > 200 set @wb = @p - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                  if @j - @p > 128 set @an = substring(@w, @p - @wb + 1, 128); else set @an = substring(@w, @p - @wb + 1, @j - @p);
                  set @found = 0;
                  while @j <= @l and @found = 0
                  begin
                     if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                     if substring(@w, @j - @wb + 1, 1) collate Latin1_General_BIN2 > N' ' set @found = 1; else set @j += 1;
                  end
                  if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                  if substring(@w, @j - @wb + 1, 1) <> N'=' set @bad = 1;
                  else
                  begin
                     set @j += 1;
                     set @found = 0;
                     while @j <= @l and @found = 0
                     begin
                        if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                        if substring(@w, @j - @wb + 1, 1) collate Latin1_General_BIN2 > N' ' set @found = 1; else set @j += 1;
                     end
                     if @j > @we begin if @j > 200 set @wb = @j - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                     set @qc = substring(@w, @j - @wb + 1, 1);
                     if @qc <> N'"' and @qc <> N'''' set @bad = 1;
                     else
                     begin
                        set @vs = @j + 1; set @k = @vs;
                        set @found = 0;
                        while @k <= @l and @found = 0
                        begin
                           if @k > @we begin if @k > 200 set @wb = @k - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                           if substring(@w, @k - @wb + 1, 1) = @qc set @found = 1; else set @k += 1;
                        end
                        if @k > @l set @bad = 1;
                        else
                        begin
                           set @ve = @k - 1;
                           if @delName = N''
                           begin
                              if @an collate Latin1_General_BIN2 in (N'CachedPlanSize', N'CompileTime', N'CompileCPU', N'CompileMemory', N'DegreeOfParallelism', N'EffectiveDegreeOfParallelism', N'MemoryGrant', N'DispatcherPlanHandle', N'StatementCompId', N'StatementId', N'StatementSubTreeCost', N'StatementEstRows', N'StatementOptmEarlyAbortReason', N'RetrievedFromCache', N'BatchSqlHandle', N'StatementSqlHandle', N'ParameterizedPlanHandle', N'DatabaseContextSettingsId', N'ParentObjectId', N'QueryCompilationReplay', N'TableCardinality', N'EstimatedRowsRead', N'EstimateRowsWithoutRowGoal', N'AdaptiveThresholdRows', N'StatsCollectionId', N'ParameterCompiledValue', N'ParameterRuntimeValue', N'UsePlan', N'PlanGuideName', N'PlanGuideDB', N'TemplatePlanGuideName', N'TemplatePlanGuideDB', N'NonParallelPlanReason', N'CardinalityEstimationModelVersion')
                                 or (@StatementText = 0 and @an collate Latin1_General_BIN2 in (N'StatementText', N'ParameterizedText', N'QueryHash'))
                              begin                                                                /* deleted with the space before it */
                                 if @ws > @seg
                                 begin
                                    if @ws - @seg > 4000 begin set @out += @b + substring(@qplan, @seg, @ws - @seg); set @b = N''; end
                                    else begin set @g = substring(@qplan, @seg, @ws - @seg); if len(@b + N'.') - 1 + @ws - @seg <= 4000 set @b += @g; else begin set @out += @b; set @b = @g; end end
                                 end
                                 set @seg = @ve + 2;
                              end
                              else if @an collate Latin1_General_BIN2 in (N'EstimateRows', N'EstimateIO', N'EstimateCPU', N'AvgRowSize', N'EstimatedTotalSubtreeCost', N'EstimateRebinds', N'EstimateRewinds', N'Impact')
                              begin                                                                /* neutralised: required by the schema */
                                 if @vs < @wb begin if @vs > 200 set @wb = @vs - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                                 if @ve - @vs + 1 <> 1 or substring(@w, @vs - @wb + 1, 1) <> N'0'
                                 begin
                                    if @vs - @seg > 3999 begin set @out += @b + substring(@qplan, @seg, @vs - @seg) + N'0'; set @b = N''; end
                                    else begin set @g = substring(@qplan, @seg, @vs - @seg) + N'0'; if len(@b + N'.') + @vs - @seg <= 4000 set @b += @g; else begin set @out += @b; set @b = @g; end end
                                    set @seg = @ve + 1;
                                 end
                              end
                              else if @an collate Latin1_General_BIN2 = N'Build'
                              begin                                                                /* major.minor only */
                                 set @p = @vs;
                                 if @p < @wb begin if @p > 200 set @wb = @p - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                                 while @p <= @ve and substring(@w, @p - @wb + 1, 1) <> N'.' set @p += 1;
                                 if @p < @ve
                                 begin
                                    set @p += 1;
                                    while @p <= @ve and substring(@w, @p - @wb + 1, 1) <> N'.' set @p += 1;
                                    if @p <= @ve
                                    begin
                                       if @p - @seg > 4000 begin set @out += @b + substring(@qplan, @seg, @p - @seg); set @b = N''; end
                                       else begin set @g = substring(@qplan, @seg, @p - @seg); if len(@b + N'.') - 1 + @p - @seg <= 4000 set @b += @g; else begin set @out += @b; set @b = @g; end end
                                       set @seg = @ve + 1;
                                    end
                                 end
                              end
                              else
                              begin                                                                /* a value kept: parsed when literal-bearing, generated names and masked names replaced; in pieces of up to 3,900 characters */
                                 if @inTop = 0
                                                  and (@an collate Latin1_General_BIN2 in (N'ScalarString', N'ConstValue', N'RemoteQuery', N'RemoteObject', N'Expression')
                                                       or (@StatementText = 2 and @an collate Latin1_General_BIN2 in (N'StatementText', N'ParameterizedText'))) set @lit = 1;
                                 else set @lit = 0;
                                 set @ps = @vs;
                                 while @ps <= @ve
                                 begin
                                    if @ve - @ps + 1 <= 3900 set @pe = @ve;
                                    else
                                    begin                                                          /* the cut: the last comma of the lowest nesting depth, outside quotes and brackets, before 3,900 characters */
                                       set @v = substring(@qplan, @ps, 3900); set @p = 1; set @depth = 0; set @inq = 0; set @inb = 0; set @c0 = 0; set @c1 = 0; set @c2 = 0; set @c3 = 0;
                                       while @p <= 3900
                                       begin
                                          set @c = substring(@v, @p, 1);
                                          if @inq = 1 begin if @c = N'''' set @inq = 0; else if @c = N'&' and substring(@v, @p, 6) = N'&apos;' begin set @inq = 0; set @p += 5; end end   /* the value is escaped: an apostrophe is &apos; */
                                          else if @inb = 1 begin if @c = N']' set @inb = 0; end
                                          else if @c = N'''' set @inq = 1;
                                          else if @c = N'&' and substring(@v, @p, 6) = N'&apos;' begin set @inq = 1; set @p += 5; end
                                          else if @c = N'[' set @inb = 1;
                                          else if @c = N'(' set @depth += 1;
                                          else if @c = N')' set @depth -= 1;
                                          else if @c = N',' and @p > 1 begin if @depth = 0 set @c0 = @p; else if @depth = 1 set @c1 = @p; else if @depth = 2 set @c2 = @p; else if @depth = 3 set @c3 = @p; end   /* a comma at the start of a piece is the previous cut */
                                          set @p += 1;
                                       end
                                       if @c0 > 0 set @cut = @c0; else if @c1 > 0 set @cut = @c1; else if @c2 > 0 set @cut = @c2; else if @c3 > 0 set @cut = @c3; else set @cut = 3901;
                                       set @pe = @ps + @cut - 2;                                   /* the piece ends before the comma */
                                    end
                                    set @pl = @pe - @ps + 1;
                                    set @v = substring(@qplan, @ps, @pl); set @changed = 0;
                                    if @lit = 1
                                    begin                                                          /* a literal-bearing value: unescaped, parsed as T-SQL, escaped again */
                                       set @u = N''; set @q = 1; set @p = 1; set @n = @pl;
                                       while @p <= @n
                                       begin
                                          if substring(@v, @p, 1) = N'&'
                                          begin
                                             set @k = @p + 1;
                                             while @k <= @n and @k <= @p + 10 and substring(@v, @k, 1) <> N';' set @k += 1;
                                             if @k <= @n and substring(@v, @k, 1) = N';'
                                             begin
                                                set @x = substring(@v, @p + 1, @k - @p - 1); set @m = null;
                                                if @x collate Latin1_General_BIN2 = N'amp' set @m = N'&';
                                                else if @x collate Latin1_General_BIN2 = N'lt' set @m = N'<';
                                                else if @x collate Latin1_General_BIN2 = N'gt' set @m = N'>';
                                                else if @x collate Latin1_General_BIN2 = N'quot' set @m = N'"';
                                                else if @x collate Latin1_General_BIN2 = N'apos' set @m = N'''';
                                                else if substring(@x, 1, 1) = N'#' and @k - @p - 1 >= 2
                                                begin
                                                   set @code = 0; set @found = 1;
                                                   if substring(@x, 2, 1) collate Latin1_General_BIN2 = N'x' or substring(@x, 2, 1) collate Latin1_General_BIN2 = N'X'
                                                   begin
                                                      set @j = 3;
                                                      if @k - @p - 1 < 3 set @found = 0;
                                                      while @j <= @k - @p - 1 and @found = 1
                                                      begin
                                                         set @d = substring(@x, @j, 1);
                                                         if @d collate Latin1_General_BIN2 between N'0' and N'9' set @code = @code * 16 + convert(int, convert(varbinary(2), @d)) / 256 - 48;
                                                         else if @d collate Latin1_General_BIN2 between N'A' and N'F' set @code = @code * 16 + convert(int, convert(varbinary(2), @d)) / 256 - 55;
                                                         else if @d collate Latin1_General_BIN2 between N'a' and N'f' set @code = @code * 16 + convert(int, convert(varbinary(2), @d)) / 256 - 87;
                                                         else set @found = 0;
                                                         if @code > 65535 set @found = 0;
                                                         set @j += 1;
                                                      end
                                                   end
                                                   else
                                                   begin
                                                      set @j = 2;
                                                      while @j <= @k - @p - 1 and @found = 1
                                                      begin
                                                         set @d = substring(@x, @j, 1);
                                                         if @d collate Latin1_General_BIN2 between N'0' and N'9' set @code = @code * 10 + convert(int, convert(varbinary(2), @d)) / 256 - 48;
                                                         else set @found = 0;
                                                         if @code > 65535 set @found = 0;
                                                         set @j += 1;
                                                      end
                                                   end
                                                   if @found = 1 and @code between 1 and 65535 set @m = convert(nchar(1), convert(binary(2), (@code % 256) * 256 + @code / 256));
                                                end
                                                if @m is not null
                                                begin
                                                   set @u += substring(@v, @q, @p - @q) + @m; set @q = @k + 1; set @p = @k;
                                                end
                                             end
                                          end
                                          set @p += 1;
                                       end
                                       if @n >= @q set @u += substring(@v, @q, @n - @q + 1);
                                       set @m = SqlBLT.fnParseSQLJson_Interp(@u, @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, 0, 1, N'?');
                                       if @m is null set @m = @u;
                                       set @x = N''; set @q = 1; set @p = 1; set @n = len(@m + N'.') - 1;
                                       while @p <= @n
                                       begin
                                          set @d = substring(@m, @p, 1);
                                          if @d collate Latin1_General_BIN2 < N' ' or @d = N'&' or @d = N'<' or @d = N'>' or @d = N'"' or @d = N''''
                                          begin
                                             if @d = N'&' set @u = N'&amp;';
                                             else if @d = N'<' set @u = N'&lt;';
                                             else if @d = N'>' set @u = N'&gt;';
                                             else if @d = N'"' set @u = N'&quot;';
                                             else if @d = N'''' set @u = N'&apos;';
                                             else
                                             begin
                                                if @hexLower = -1
                                                begin                                              /* the engine's letter case for character references, from the plan itself */
                                                   set @hexLower = 0; set @k = 1;
                                                   while @k <= @l - 4 and @hexLower = 0
                                                   begin
                                                      if @k < @wb or @k + 4 > @we begin if @k > 200 set @wb = @k - 200; else set @wb = 1; set @w = substring(@qplan, @wb, 4000); set @we = @wb + len(@w + N'.') - 2; end
                                                      if substring(@w, @k - @wb + 1, 1) = N'&' and substring(@w, @k - @wb + 1, 3) = N'&#x' and substring(@w, @k - @wb + 4, 2) collate Latin1_General_BIN2 in (N'd;', N'a;') set @hexLower = 1;
                                                      set @k += 1;
                                                   end
                                                end
                                                if @d collate Latin1_General_BIN2 = @cr if @hexLower = 1 set @u = N'&#xd;'; else set @u = N'&#xD;';
                                                else if @d collate Latin1_General_BIN2 = @lf if @hexLower = 1 set @u = N'&#xa;'; else set @u = N'&#xA;';
                                                else if @d collate Latin1_General_BIN2 = @tab set @u = N'&#x9;';
                                                else
                                                begin
                                                   set @code = convert(int, convert(varbinary(2), @d)); set @code = (@code % 256) * 256 + @code / 256;
                                                   set @h = convert(varchar(8), convert(varbinary(4), @code), 2);
                                                   while len(@h) > 1 and substring(@h, 1, 1) = '0' set @h = substring(@h, 2, 8);
                                                   set @u = N'&#x' + convert(nvarchar(8), @h) + N';';
                                                end
                                             end
                                             set @x += substring(@m, @q, @p - @q) + @u; set @q = @p + 1;
                                          end
                                          set @p += 1;
                                       end
                                       if @n >= @q set @x += substring(@m, @q, @n - @q + 1);
                                       if @x collate Latin1_General_BIN2 <> @v begin set @v = @x; set @changed = 1; end
                                    end
                                    /* a system-generated name: __ then 16 upper-case hexadecimal digits not followed by an identifier character */
                                    set @n = len(@v + N'.') - 1; set @p = 1;
                                    while @p <= @n - 17
                                    begin
                                       if substring(@v, @p, 2) = N'__'
                                       begin
                                          set @found = 1; set @k = @p + 2;
                                          while @k <= @p + 17 and @found = 1
                                          begin
                                             set @d = substring(@v, @k, 1);
                                             if @d collate Latin1_General_BIN2 between N'0' and N'9' or @d collate Latin1_General_BIN2 between N'A' and N'F' set @k += 1;
                                             else set @found = 0;
                                          end
                                          if @found = 1
                                          begin
                                             set @d = substring(@v, @p + 18, 1);
                                             if @p + 18 <= @n and (@d collate Latin1_General_BIN2 between N'0' and N'9' or @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d = N'_') set @found = 0;
                                          end
                                          if @found = 1
                                          begin
                                             set @v = substring(@v, 1, @p + 1) + N'?' + substring(@v, @p + 18, @n - @p - 17); set @n -= 15; set @changed = 1; set @p += 2;
                                          end
                                       end
                                       set @p += 1;
                                    end
                                    /* names to mask, as whole words, in the values that carry names */
                                    if @dbCount > 0 and @an collate Latin1_General_BIN2 in (N'ScalarString', N'ConstValue', N'StatementText', N'ParameterizedText', N'Expression', N'RemoteQuery', N'RemoteObject', N'Database', N'Schema', N'Table', N'Index')
                                    begin
                                       set @nmPos = 2;
                                       while @nmPos < len(@dbList)
                                       begin
                                          set @k = @nmPos;
                                          while substring(@dbList, @k, 1) <> N'|' set @k += 1;
                                          set @nm = substring(@dbList, @nmPos, @k - @nmPos); set @nl = @k - @nmPos; set @nmPos = @k + 1;
                                          set @n = len(@v + N'.') - 1; set @p = 1;
                                          while @p <= @n - @nl + 1
                                          begin
                                             if substring(@v, @p, @nl) collate Latin1_General_BIN2 = @nm
                                             begin
                                                set @found = 1;
                                                if @p > 1
                                                begin
                                                   set @d = substring(@v, @p - 1, 1);
                                                   if @d collate Latin1_General_BIN2 between N'0' and N'9' or @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d = N'_' or @d = N'@' or @d = N'#' or @d = N'$' set @found = 0;
                                                end
                                                if @found = 1 and @p + @nl <= @n
                                                begin
                                                   set @d = substring(@v, @p + @nl, 1);
                                                   if @d collate Latin1_General_BIN2 between N'0' and N'9' or @d collate Latin1_General_BIN2 between N'A' and N'Z' or @d collate Latin1_General_BIN2 between N'a' and N'z' or @d = N'_' or @d = N'@' or @d = N'#' or @d = N'$' set @found = 0;
                                                end
                                                if @found = 1
                                                begin
                                                   set @v = substring(@v, 1, @p - 1) + N'?' + substring(@v, @p + @nl, @n - @p - @nl + 1); set @n = @n - @nl + 1; set @changed = 1;
                                                end
                                             end
                                             set @p += 1;
                                          end
                                       end
                                    end
                                    if @changed = 1
                                    begin
                                       if @ps - @seg > 3999 begin set @out += @b + substring(@qplan, @seg, @ps - @seg) + @v; set @b = N''; end
                                       else
                                       begin                                                       /* two 4,000-character values concatenated are cut at 4,000: the LOB takes what does not fit */
                                          set @g = substring(@qplan, @seg, @ps - @seg);
                                          if len(@b + N'.') - 1 + @ps - @seg + len(@v + N'.') - 1 <= 4000 set @b += @g + @v;
                                          else if @ps - @seg + len(@v + N'.') - 1 <= 4000 begin set @out += @b; set @b = @g + @v; end
                                          else begin set @out += convert(nvarchar(max), @b) + @g + @v; set @b = N''; end
                                       end
                                       set @seg = @pe + 1;
                                    end
                                    set @ps = @pe + 1;
                                 end
                              end
                           end
                           set @j = @ve + 2;
                        end
                     end
                  end
               end
               end
            end
            if @bad = 0
            begin
               if @selfClose = 1
               begin
                  if @delName <> N'' and @delDepth = 0 and @name collate Latin1_General_BIN2 = @delName begin set @delName = N''; set @seg = @j + 2; end
                  set @i = @j + 2;
               end
               else
               begin
                  if @delName <> N''
                  begin
                     if @name collate Latin1_General_BIN2 = @delName set @delDepth += 1;
                  end
                  else if @name collate Latin1_General_BIN2 = N'TopExpression' set @inTop += 1;
                  set @i = @j + 1;
               end
            end
         end
      end
   end
   if @bad = 1 or @delName <> N'' return @qplan;
   if @seg <= @l set @out += @b + substring(@qplan, @seg, @l - @seg + 1); else set @out += @b;
   return @out;
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.fnParseQPlan_Interp';
/* Native compilation. With @NativeCompilation = 1 the parsers are also created natively compiled, as SqlBLT.fnParseSQLJson_InMem
   and SqlBLT.fnParseQPlan_InMem, where the engine supports it: SQL Server 2016 or
   later with In-Memory OLTP (every edition from 2016 SP1), Azure SQL Database Premium / Business Critical, Azure SQL Managed
   Instance Business Critical. SQL Server needs a MEMORY_OPTIMIZED_DATA filegroup with one container: when the database has
   none, filegroup SqlBLT_mo is added with a container named <database>_SqlBLT_mo beside the primary data file (before SQL
   Server 2025 a memory-optimized filegroup cannot be removed again); an existing one is used. Azure SQL Database manages that
   filegroup itself. Each _InMem function is created from the definition of its _Interp function, with its name and the native
   header, so the two produce identical results. SqlBLT.Collect, SqlBLT.load_sessions and SqlBLT.fnParseSQL call the _InMem
   functions when they exist and the _Interp functions otherwise. Any failure leaves the _Interp functions alone in place and
   is printed. */
declare @NativeCompilation bit = 1;   -- 0 = the interpreted functions only, and no filegroup is added
declare @edition int = convert(int, serverproperty('EngineEdition'))                                             -- 5 = Azure SQL Database, 8 = Managed Instance
      , @major int = convert(int, parsename(convert(varchar(32), serverproperty('ProductVersion')), 4))
      , @xtp int = convert(int, databasepropertyex(db_name(), 'IsXTPSupported'))
      , @def1 nvarchar(max) = object_definition(object_id('SqlBLT.fnParseSQLJson_Interp'))
      , @def2 nvarchar(max) = object_definition(object_id('SqlBLT.fnParseQPlan_Interp'))
      , @ddl nvarchar(max), @why nvarchar(2048), @pn nvarchar(260), @fg sysname, @cut int, @p1 int, @p2 int, @step nvarchar(40) = N'';
if @NativeCompilation = 0 set @why = N'option @NativeCompilation = 0';
else if isnull(@xtp, 0) <> 1 set @why = N'In-Memory OLTP is not supported by this engine or service tier';
else if @edition not in (5, 8) and @major < 13 set @why = N'SQL Server 2016 or later is needed';
if @why is null
begin
   begin try
      set @step = N'memory-optimized filegroup';
      if @edition <> 5 and not exists (select 1 from sys.filegroups where type = 'FX')
      begin
         set @ddl = N'alter database ' + quotename(db_name()) + N' add filegroup SqlBLT_mo contains memory_optimized_data;';
         exec (@ddl);
      end
      if @edition <> 5 and not exists (select 1 from sys.database_files f join sys.filegroups g on g.data_space_id = f.data_space_id where g.type = 'FX')
      begin
         select @fg = name from sys.filegroups where type = 'FX';
         select @pn = physical_name from sys.database_files where file_id = 1;
         set @cut = patindex('%[\/]%', reverse(@pn));                                                                -- directory of the primary data file, either separator
         set @ddl = N'alter database ' + quotename(db_name()) + N' add file (name = N''SqlBLT_mo'''
                  + case when @edition = 8 then N'' else N', filename = ' + quotename(left(@pn, len(@pn) - @cut + 1) + db_name() + N'_SqlBLT_mo', '''') end
                  + N') to filegroup ' + quotename(@fg) + N';';
         exec (@ddl);
      end
      set @step = N'SqlBLT.fnParseSQLJson_InMem';
      set @ddl = replace(@def1, N'create function SqlBLT.fnParseSQLJson_Interp (', N'create function SqlBLT.fnParseSQLJson_InMem (');
      set @p1 = charindex(N'with schemabinding', @ddl); set @p2 = charindex(N'begin', @ddl, @p1);
      if @def1 is null or len(@ddl) <> len(@def1) - 1 or @p1 = 0 or @p2 = 0 raiserror('function header not recognised', 16, 1);
      set @ddl = stuff(stuff(@ddl, @p2, 5, N'begin atomic with (transaction isolation level = snapshot, language = N''us_english'')'), @p1, 18, N'with native_compilation, schemabinding');
      exec (@ddl);
      set @step = N'SqlBLT.fnParseQPlan_InMem';                                                          -- the same, and it calls the natively compiled SQL parser
      set @ddl = replace(replace(@def2, N'create function SqlBLT.fnParseQPlan_Interp (', N'create function SqlBLT.fnParseQPlan_InMem ('), N'SqlBLT.fnParseSQLJson_Interp(', N'SqlBLT.fnParseSQLJson_InMem(');
      set @p1 = charindex(N'with schemabinding', @ddl); set @p2 = charindex(N'begin', @ddl, @p1);
      if @def2 is null or len(@ddl) <> len(@def2) - 2 or @p1 = 0 or @p2 = 0 raiserror('function header or parser call not recognised', 16, 1);
      set @ddl = stuff(stuff(@ddl, @p2, 5, N'begin atomic with (transaction isolation level = snapshot, language = N''us_english'')'), @p1, 18, N'with native_compilation, schemabinding');
      exec (@ddl);
   end try
   begin catch
      set @why = @step + N': error ' + convert(nvarchar(10), error_number()) + N': ' + error_message();
      if error_number() = 35221 and @step = N'memory-optimized filegroup'                                 -- SQL Server 2022 before CU1: a misleading availability group message
         set @why = N'the In-Memory container could not be added to this database (error 35221).' + nchar(13) + nchar(10)
                  + N'   This instance (SQL Server ' + convert(nvarchar(64), serverproperty('ProductVersion')) + N' ' + convert(nvarchar(32), serverproperty('ProductLevel'))
                  + isnull(N' ' + convert(nvarchar(32), serverproperty('ProductUpdateLevel')), N'') + N') has a known SQL Server 2022 defect, fixed in Cumulative Update 1,' + nchar(13) + nchar(10)
                  + N'   that rejects this step with a message about availability groups; the database is not in an availability group and nothing is wrong with it.' + nchar(13) + nchar(10)
                  + N'   SqlBLT is installed and collects normally, with the slower interpreted parsing functions.' + nchar(13) + nchar(10)
                  + N'   To use the natively compiled functions: install the latest SQL Server 2022 cumulative update (or, without patching, run' + nchar(13) + nchar(10)
                  + N'   DBCC TRACEON (12324, -1);), then run this script again with @DropExistingObjects = 1 (it drops the data captured so far).';
      if object_id('SqlBLT.fnParseQPlan_InMem', 'FN') is not null drop function SqlBLT.fnParseQPlan_InMem;             -- no part of the natively compiled pair stays
      if object_id('SqlBLT.fnParseSQLJson_InMem', 'FN') is not null drop function SqlBLT.fnParseSQLJson_InMem;
   end catch
end
if @why is not null print N'SqlBLT setup: native compilation not applied: ' + @why;
end
go

/* ===== SECTION 7: PROCEDURES ===== */
begin
declare @sqlblt_batch nvarchar(max) = (select x.text from sys.dm_exec_requests r cross apply sys.dm_exec_sql_text(r.sql_handle) x where r.session_id = @@spid);
/*[[ SqlBLT.load_sessions ]]
/* SqlBLT.load_sessions
   Loads the rows of one insert into SqlBLT.sessions: adds new dictionary values, parses and stores any text or plan given, and
   writes one SqlBLT.session_base row per row, with the reference counts of the rows in SqlBLT.ref_counts. The trigger calls it with
   the rows; a procedure's plan is cached and reused, where a trigger's plan is recompiled when the number of rows inserted
   changes. */
create procedure SqlBLT.load_sessions @rows SqlBLT.sessions_rows readonly
as
begin
   set nocount on;

   /* dictionary values not seen before */
   insert SqlBLT.ref_value (bpat_id, bpat_value_hash, bpat_value)
   select x.bpat_id, hashbytes('MD5', x.v), x.v
   from   (
           select 1, i.req_status from @rows i where i.req_status is not null and i.req_status <> N''
           union
           select 2, i.session_status from @rows i where i.session_status is not null and i.session_status <> N''
           union
           select 3, i.command from @rows i where i.command is not null and i.command <> N''
           union
           select 4, i.conn_db from @rows i where i.conn_db is not null and i.conn_db <> N''
           union
           select 5, i.auth_db from @rows i where i.auth_db is not null and i.auth_db <> N''
           union
           select 6, i.sqltext_objname from @rows i where i.sqltext_objname is not null and i.sqltext_objname <> N''
           union
           select 7, i.wait_dbname from @rows i where i.wait_dbname is not null and i.wait_dbname <> N''
           union
           select 8, i.wait_schname from @rows i where i.wait_schname is not null and i.wait_schname <> N''
           union
           select 9, i.wait_objname from @rows i where i.wait_objname is not null and i.wait_objname <> N''
           union
           select 10, i.wait_object_type from @rows i where i.wait_object_type is not null and i.wait_object_type <> N''
           union
           select 11, i.wait_indexname from @rows i where i.wait_indexname is not null and i.wait_indexname <> N''
           union
           select 12, i.wait_filename from @rows i where i.wait_filename is not null and i.wait_filename <> N''
           union
           select 13, i.wait_filepath from @rows i where i.wait_filepath is not null and i.wait_filepath <> N''
           union
           select 14, i.wait_resource from @rows i where i.wait_resource is not null and i.wait_resource <> N''
           union
           select 15, i.last_wait_type from @rows i where i.last_wait_type is not null and i.last_wait_type <> N''
           union
           select 16, i.wait_type from @rows i where i.wait_type is not null and i.wait_type <> N''
           union
           select 17, i.task_wait_type from @rows i where i.task_wait_type is not null and i.task_wait_type <> N''
           union
           select 18, i.req_mode from @rows i where i.req_mode is not null and i.req_mode <> N''
           union
           select 19, i.tran_name from @rows i where i.tran_name is not null and i.tran_name <> N''
           union
           select 20, i.resource_type from @rows i where i.resource_type is not null and i.resource_type <> N''
           union
           select 21, i.resource_subtype from @rows i where i.resource_subtype is not null and i.resource_subtype <> N''
           union
           select 22, i.resource_description from @rows i where i.resource_description is not null and i.resource_description <> N''
           union
           select 23, i.host_name from @rows i where i.host_name is not null and i.host_name <> N''
           union
           select 24, i.program_name from @rows i where i.program_name is not null and i.program_name <> N''
           union
           select 25, i.client_interface_name from @rows i where i.client_interface_name is not null and i.client_interface_name <> N''
           union
           select 26, i.login_name from @rows i where i.login_name is not null and i.login_name <> N''
           union
           select 27, i.net_transport from @rows i where i.net_transport is not null and i.net_transport <> N''
           union
           select 28, i.protocol_type from @rows i where i.protocol_type is not null and i.protocol_type <> N''
           union
           select 29, i.encrypt_option from @rows i where i.encrypt_option is not null and i.encrypt_option <> N''
           union
           select 30, i.auth_scheme from @rows i where i.auth_scheme is not null and i.auth_scheme <> N''
           union
           select 31, i.client_net_address from @rows i where i.client_net_address is not null and i.client_net_address <> N''
           union
           select 32, i.local_net_address from @rows i where i.local_net_address is not null and i.local_net_address <> N''
           union
           select 33, i.error_message from @rows i where i.error_message is not null and i.error_message <> N''
          ) x (bpat_id, v)
   where  not exists (select 1 from SqlBLT.ref_value a where a.bpat_id = x.bpat_id and a.bpat_value_hash = hashbytes('MD5', x.v));

   /* text given on the row whose raw hash has no key row: templated, stored once per template hash with its original text, keyed
      (SqlBLT.Collect does this itself before inserting its rows); plans given on the row: the same through the plan parser.
      Both use the collect defaults: names kept, statement text parsed, missing indexes removed, both forms stored. The natively
      compiled parsers (_InMem) are used when they are installed, the interpreted ones (_Interp) otherwise */
   declare @inmem bit = 0;
   if object_id('SqlBLT.fnParseSQLJson_InMem', 'FN') is not null and object_id('SqlBLT.fnParseQPlan_InMem', 'FN') is not null set @inmem = 1;
   declare @tn table (chash varchar(88) not null primary key, text nvarchar(max) null, template nvarchar(max) null, tchash varchar(88) null);
   insert @tn (chash, text)
   select i.sqltext_chash, i.sqltext_unparsed
   from   @rows i
   where  i.sqltext_unparsed is not null and i.sqltext_chash is not null
     and  i.id = (select min(i2.id) from @rows i2 where i2.sqltext_chash = i.sqltext_chash and i2.sqltext_unparsed is not null)
     and  not exists (select 1 from SqlBLT.ref_sqltext_key k where k.sqltext_chash = i.sqltext_chash);
   if @inmem = 1 update @tn set template = SqlBLT.fnParseSQLJson_InMem(replace(text, nchar(0), N' '), 1, 1, 1, 0, 1, N'?');
   else update @tn set template = SqlBLT.fnParseSQLJson_Interp(replace(text, nchar(0), N' '), 1, 1, 1, 0, 1, N'?');
   update n set tchash = cast('' as xml).value('xs:base64Binary(sql:column("x.hb"))', 'varchar(88)')
   from   @tn n cross apply (select hb = hashbytes('SHA1', n.template)) x;
   insert SqlBLT.ref_sqltext (sqltext_chash, sqltext_parsed, sqltextleading, sqltext_unparsed)
   select n.tchash, compress(n.template), left(n.template, 2048), compress(n.text)
   from   (select tchash, template, text, rn = row_number() over (partition by tchash order by chash) from @tn) n
   where  n.rn = 1 and not exists (select 1 from SqlBLT.ref_sqltext t where t.sqltext_chash = n.tchash);
   insert SqlBLT.ref_sqltext_key (sqltext_chash, sqltextid)
   select n.chash, t.sqltextid from @tn n join SqlBLT.ref_sqltext t on t.sqltext_chash = n.tchash;

   declare @pn table (chash varchar(88) not null primary key, plan_xml nvarchar(max) null, template nvarchar(max) null, tchash varchar(88) null);
   insert @pn (chash, plan_xml)
   select i.qplan_chash, i.qplan_unparsed
   from   @rows i
   where  i.qplan_unparsed is not null and i.qplan_chash is not null
     and  i.id = (select min(i2.id) from @rows i2 where i2.qplan_chash = i.qplan_chash and i2.qplan_unparsed is not null)
     and  not exists (select 1 from SqlBLT.ref_qplan_key k where k.qplan_chash = i.qplan_chash);
   if @inmem = 1 update @pn set template = SqlBLT.fnParseQPlan_InMem(plan_xml, 2, 1, 1, 1, 0);
   else update @pn set template = SqlBLT.fnParseQPlan_Interp(plan_xml, 2, 1, 1, 1, 0);
   update n set tchash = cast('' as xml).value('xs:base64Binary(sql:column("x.hb"))', 'varchar(88)')
   from   @pn n cross apply (select hb = hashbytes('SHA1', n.template)) x;
   insert SqlBLT.ref_qplan (qplan_chash, qplan_parsed, qplan_unparsed)
   select n.tchash, compress(n.template), compress(n.plan_xml)
   from   (select tchash, template, plan_xml, rn = row_number() over (partition by tchash order by chash) from @pn) n
   where  n.rn = 1 and not exists (select 1 from SqlBLT.ref_qplan q where q.qplan_chash = n.tchash);
   insert SqlBLT.ref_qplan_key (qplan_chash, qplanid)
   select n.chash, q.qplanid from @pn n join SqlBLT.ref_qplan q on q.qplan_chash = n.tchash;
   insert SqlBLT.ref_qplan_hash (query_plan_hash, qplanid)
   select i.query_plan_hash, min(k.qplanid)
   from   @rows i join SqlBLT.ref_qplan_key k on k.qplan_chash = i.qplan_chash
   where  i.query_plan_hash is not null and i.query_plan_hash <> 0x0000000000000000
     and  not exists (select 1 from SqlBLT.ref_qplan_hash h where h.query_plan_hash = i.query_plan_hash)
   group by i.query_plan_hash;

   /* the reference counts of the texts and plans of the rows (SqlBLT.ref_counts: objid 6 = session_base, ref_objid 1 = ref_sqltext,
      3 = ref_qplan, 16 = ref_value), added before the rows are written: SqlBLT.MaintainPartitions deletes a text or plan only
      while it has no count, so one that these rows reference is kept. The counts and the rows are one transaction, that of the
      insert into SqlBLT.sessions */
   declare @c table (ref_objid smallint not null, ref_id int not null, n int not null, primary key clustered (ref_objid, ref_id));
   insert @c (ref_objid, ref_id, n)
   select 1, st.sqltextid, count(*) from @rows i join SqlBLT.ref_sqltext_key st on st.sqltext_chash = i.sqltext_chash group by st.sqltextid
   union all
   select 3, x.qplanid, count(*)
   from  (select qplanid = coalesce(qp.qplanid, qh.qplanid)
          from   @rows i left join SqlBLT.ref_qplan_key qp on qp.qplan_chash = i.qplan_chash left join SqlBLT.ref_qplan_hash qh on qh.query_plan_hash = i.query_plan_hash) x
   where  x.qplanid is not null
   group by x.qplanid;
   insert SqlBLT.ref_counts (objid, ref_objid, ref_id, ref_count)
   select 6, c.ref_objid, c.ref_id, 0 from @c c
   where  not exists (select 1 from SqlBLT.ref_counts x with (updlock, holdlock, forceseek) where x.objid = 6 and x.ref_objid = c.ref_objid and x.ref_id = c.ref_id);
   update x set x.ref_count += c.n from @c c join SqlBLT.ref_counts x with (forceseek) on x.objid = 6 and x.ref_objid = c.ref_objid and x.ref_id = c.ref_id;
   /* the keys of the rows written, for their counts below */
   declare @o table (req_status_id int null, session_status_id int null, command_id int null, conn_db_id int null, auth_db_id int null, sqltext_objname_id int null, wait_dbname_id int null
                   , wait_schname_id int null, wait_objname_id int null, wait_object_type_id int null, wait_indexname_id int null, wait_filename_id int null, wait_filepath_id int null, wait_resource_id int null
                   , last_wait_type_id int null, wait_type_id int null, task_wait_type_id int null, req_mode_id int null, tran_name_id int null, resource_type_id int null, resource_subtype_id int null
                   , resource_descr_id int null, host_name_id int null, program_name_id int null, client_interface_id int null, login_name_id int null, net_transport_id int null, protocol_type_id int null
                   , encrypt_option_id int null, auth_scheme_id int null, client_net_addr_id int null, local_net_addr_id int null, error_message_id int null, sqltextid int null, qplanid int null);

   /* session_base rows */
   insert SqlBLT.session_base ([now], row_id, BLT, session_id, blocked, topblock, req_status_id, session_status_id, open_trans, elapsed_ms, wait_time_ms, req_cpu_ms, req_logical_reads, req_phys_reads, req_writes, mem_used, command_id, conn_dbid, conn_db_id, auth_dbid, auth_db_id, sqltext_source, sqltext_objname_id, wait_dbid, wait_dbname_id, wait_schname_id, wait_objname_id, wait_object_type_id, wait_index_id, wait_indexname_id, wait_partition_number, wait_filename_id, wait_filepath_id, wait_object_id, wait_file_id, wait_resource_id, last_wait_type_id, connect_time, last_req_end_time, last_req_start_time, wait_type_id, task_wait_type_id, task_wait_ms, is_user, req_mode_id, tran_begin_time, ms_since_tran_begin_time, tran_name_id, is_implicit_tran, resource_type_id, resource_subtype_id, resource_descr_id, resource_associated_entity_id, resource_lock_partition, statement_start_offset, statement_end_offset, query_hash, query_plan_hash, host_name_id, program_name_id, host_process_id, client_version, client_interface_id, login_name_id, tran_isolation_level, lock_timeout, deadlock_priority, net_transport_id, protocol_type_id, protocol_version, encrypt_option_id, auth_scheme_id, node_affinity, conn_packet_reads, conn_packet_writes, conn_last_read, conn_last_write, net_packet_size, client_net_addr_id, client_tcp_port, local_net_addr_id, local_tcp_port, sql_handle, secs_since_last_req_end, isdbccpage, waittype, qplan_key, plan_handle, percent_complete, est_completion_time, pass, error_number, error_message_id, sqltextid, qplanid, req_wait_ms_inc, req_cpu_ms_inc, req_logical_reads_inc, req_phys_reads_inc, req_writes_inc, stmt_wait_ms_inc, stmt_cpu_ms_inc, stmt_logical_reads_inc, stmt_phys_reads_inc, stmt_writes_inc, qplan_att_id, qplan_time_id)
   output inserted.req_status_id, inserted.session_status_id, inserted.command_id, inserted.conn_db_id, inserted.auth_db_id, inserted.sqltext_objname_id, inserted.wait_dbname_id
        , inserted.wait_schname_id, inserted.wait_objname_id, inserted.wait_object_type_id, inserted.wait_indexname_id, inserted.wait_filename_id, inserted.wait_filepath_id, inserted.wait_resource_id
        , inserted.last_wait_type_id, inserted.wait_type_id, inserted.task_wait_type_id, inserted.req_mode_id, inserted.tran_name_id, inserted.resource_type_id, inserted.resource_subtype_id
        , inserted.resource_descr_id, inserted.host_name_id, inserted.program_name_id, inserted.client_interface_id, inserted.login_name_id, inserted.net_transport_id, inserted.protocol_type_id
        , inserted.encrypt_option_id, inserted.auth_scheme_id, inserted.client_net_addr_id, inserted.local_net_addr_id, inserted.error_message_id, inserted.sqltextid, inserted.qplanid
   into @o (req_status_id, session_status_id, command_id, conn_db_id, auth_db_id, sqltext_objname_id, wait_dbname_id, wait_schname_id, wait_objname_id, wait_object_type_id
          , wait_indexname_id, wait_filename_id, wait_filepath_id, wait_resource_id, last_wait_type_id, wait_type_id, task_wait_type_id, req_mode_id, tran_name_id, resource_type_id
          , resource_subtype_id, resource_descr_id, host_name_id, program_name_id, client_interface_id, login_name_id, net_transport_id, protocol_type_id, encrypt_option_id, auth_scheme_id
          , client_net_addr_id, local_net_addr_id, error_message_id, sqltextid, qplanid)
   select isnull(i.now, '19000101')
        , isnull(i.id, -1)
        , i.BLT
        , i.session_id
        , i.blocked
        , i.topblock
        , d1.bpat_value_id
        , d2.bpat_value_id
        , i.open_trans
        , i.elapsed_ms
        , i.wait_time_ms
        , i.req_cpu_ms
        , i.req_logical_reads
        , i.req_phys_reads
        , i.req_writes
        , i.mem_used
        , d3.bpat_value_id
        , i.conn_dbid
        , d4.bpat_value_id
        , i.auth_dbid
        , d5.bpat_value_id
        , i.sqltext_source
        , d6.bpat_value_id
        , i.wait_dbid
        , d7.bpat_value_id
        , d8.bpat_value_id
        , d9.bpat_value_id
        , d10.bpat_value_id
        , i.wait_index_id
        , d11.bpat_value_id
        , i.wait_partition_number
        , d12.bpat_value_id
        , d13.bpat_value_id
        , i.wait_object_id
        , i.wait_file_id
        , d14.bpat_value_id
        , d15.bpat_value_id
        , i.connect_time
        , i.last_req_end_time
        , i.last_req_start_time
        , d16.bpat_value_id
        , d17.bpat_value_id
        , i.task_wait_ms
        , isnull(i.is_user, 0)
        , d18.bpat_value_id
        , i.tran_begin_time
        , i.ms_since_tran_begin_time
        , d19.bpat_value_id
        , i.is_implicit_tran
        , d20.bpat_value_id
        , d21.bpat_value_id
        , d22.bpat_value_id
        , i.resource_associated_entity_id
        , i.resource_lock_partition
        , i.statement_start_offset
        , i.statement_end_offset
        , i.query_hash
        , i.query_plan_hash
        , d23.bpat_value_id
        , d24.bpat_value_id
        , i.host_process_id
        , i.client_version
        , d25.bpat_value_id
        , d26.bpat_value_id
        , i.tran_isolation_level
        , i.lock_timeout
        , i.deadlock_priority
        , d27.bpat_value_id
        , d28.bpat_value_id
        , i.protocol_version
        , d29.bpat_value_id
        , d30.bpat_value_id
        , i.node_affinity
        , i.conn_packet_reads
        , i.conn_packet_writes
        , i.conn_last_read
        , i.conn_last_write
        , i.net_packet_size
        , d31.bpat_value_id
        , i.client_tcp_port
        , d32.bpat_value_id
        , i.local_tcp_port
        , i.sql_handle
        , i.secs_since_last_req_end
        , i.isdbccpage
        , i.waittype
        , i.qplan_key
        , i.plan_handle
        , i.percent_complete
        , i.est_completion_time
        , i.pass
        , i.error_number
        , d33.bpat_value_id
        , st.sqltextid
        , coalesce(qp.qplanid, qh.qplanid)
        , i.req_wait_ms_inc
        , i.req_cpu_ms_inc
        , i.req_logical_reads_inc
        , i.req_phys_reads_inc
        , i.req_writes_inc
        , i.stmt_wait_ms_inc
        , i.stmt_cpu_ms_inc
        , i.stmt_logical_reads_inc
        , i.stmt_phys_reads_inc
        , i.stmt_writes_inc
        , i.qplan_att_id
        , i.qplan_time_id
   from   @rows i
   left join SqlBLT.ref_value d1 on d1.bpat_id = 1 and d1.bpat_value_hash = hashbytes('MD5', i.req_status)
   left join SqlBLT.ref_value d2 on d2.bpat_id = 2 and d2.bpat_value_hash = hashbytes('MD5', i.session_status)
   left join SqlBLT.ref_value d3 on d3.bpat_id = 3 and d3.bpat_value_hash = hashbytes('MD5', i.command)
   left join SqlBLT.ref_value d4 on d4.bpat_id = 4 and d4.bpat_value_hash = hashbytes('MD5', i.conn_db)
   left join SqlBLT.ref_value d5 on d5.bpat_id = 5 and d5.bpat_value_hash = hashbytes('MD5', i.auth_db)
   left join SqlBLT.ref_value d6 on d6.bpat_id = 6 and d6.bpat_value_hash = hashbytes('MD5', i.sqltext_objname)
   left join SqlBLT.ref_value d7 on d7.bpat_id = 7 and d7.bpat_value_hash = hashbytes('MD5', i.wait_dbname)
   left join SqlBLT.ref_value d8 on d8.bpat_id = 8 and d8.bpat_value_hash = hashbytes('MD5', i.wait_schname)
   left join SqlBLT.ref_value d9 on d9.bpat_id = 9 and d9.bpat_value_hash = hashbytes('MD5', i.wait_objname)
   left join SqlBLT.ref_value d10 on d10.bpat_id = 10 and d10.bpat_value_hash = hashbytes('MD5', i.wait_object_type)
   left join SqlBLT.ref_value d11 on d11.bpat_id = 11 and d11.bpat_value_hash = hashbytes('MD5', i.wait_indexname)
   left join SqlBLT.ref_value d12 on d12.bpat_id = 12 and d12.bpat_value_hash = hashbytes('MD5', i.wait_filename)
   left join SqlBLT.ref_value d13 on d13.bpat_id = 13 and d13.bpat_value_hash = hashbytes('MD5', i.wait_filepath)
   left join SqlBLT.ref_value d14 on d14.bpat_id = 14 and d14.bpat_value_hash = hashbytes('MD5', i.wait_resource)
   left join SqlBLT.ref_value d15 on d15.bpat_id = 15 and d15.bpat_value_hash = hashbytes('MD5', i.last_wait_type)
   left join SqlBLT.ref_value d16 on d16.bpat_id = 16 and d16.bpat_value_hash = hashbytes('MD5', i.wait_type)
   left join SqlBLT.ref_value d17 on d17.bpat_id = 17 and d17.bpat_value_hash = hashbytes('MD5', i.task_wait_type)
   left join SqlBLT.ref_value d18 on d18.bpat_id = 18 and d18.bpat_value_hash = hashbytes('MD5', i.req_mode)
   left join SqlBLT.ref_value d19 on d19.bpat_id = 19 and d19.bpat_value_hash = hashbytes('MD5', i.tran_name)
   left join SqlBLT.ref_value d20 on d20.bpat_id = 20 and d20.bpat_value_hash = hashbytes('MD5', i.resource_type)
   left join SqlBLT.ref_value d21 on d21.bpat_id = 21 and d21.bpat_value_hash = hashbytes('MD5', i.resource_subtype)
   left join SqlBLT.ref_value d22 on d22.bpat_id = 22 and d22.bpat_value_hash = hashbytes('MD5', i.resource_description)
   left join SqlBLT.ref_value d23 on d23.bpat_id = 23 and d23.bpat_value_hash = hashbytes('MD5', i.host_name)
   left join SqlBLT.ref_value d24 on d24.bpat_id = 24 and d24.bpat_value_hash = hashbytes('MD5', i.program_name)
   left join SqlBLT.ref_value d25 on d25.bpat_id = 25 and d25.bpat_value_hash = hashbytes('MD5', i.client_interface_name)
   left join SqlBLT.ref_value d26 on d26.bpat_id = 26 and d26.bpat_value_hash = hashbytes('MD5', i.login_name)
   left join SqlBLT.ref_value d27 on d27.bpat_id = 27 and d27.bpat_value_hash = hashbytes('MD5', i.net_transport)
   left join SqlBLT.ref_value d28 on d28.bpat_id = 28 and d28.bpat_value_hash = hashbytes('MD5', i.protocol_type)
   left join SqlBLT.ref_value d29 on d29.bpat_id = 29 and d29.bpat_value_hash = hashbytes('MD5', i.encrypt_option)
   left join SqlBLT.ref_value d30 on d30.bpat_id = 30 and d30.bpat_value_hash = hashbytes('MD5', i.auth_scheme)
   left join SqlBLT.ref_value d31 on d31.bpat_id = 31 and d31.bpat_value_hash = hashbytes('MD5', i.client_net_address)
   left join SqlBLT.ref_value d32 on d32.bpat_id = 32 and d32.bpat_value_hash = hashbytes('MD5', i.local_net_address)
   left join SqlBLT.ref_value d33 on d33.bpat_id = 33 and d33.bpat_value_hash = hashbytes('MD5', i.error_message)
   left join SqlBLT.ref_sqltext_key st on st.sqltext_chash = i.sqltext_chash
   left join SqlBLT.ref_qplan_key qp on qp.qplan_chash = i.qplan_chash
   left join SqlBLT.ref_qplan_hash qh on qh.query_plan_hash = i.query_plan_hash;

   /* the reference counts of the rows written: their dictionary values, and their texts and plans where the rows written differ
      from the counts added above (another session changed a key row in between) */
   declare @d table (ref_objid smallint not null, ref_id int not null, n int not null, primary key clustered (ref_objid, ref_id));
   insert @d (ref_objid, ref_id, n)
   select x.ref_objid, x.ref_id, sum(x.n)
   from  (select v.ref_objid, v.ref_id, n = count(*)
          from   @o o
          cross apply (values (16, o.req_status_id), (16, o.session_status_id), (16, o.command_id), (16, o.conn_db_id), (16, o.auth_db_id), (16, o.sqltext_objname_id)
                            , (16, o.wait_dbname_id), (16, o.wait_schname_id), (16, o.wait_objname_id), (16, o.wait_object_type_id), (16, o.wait_indexname_id), (16, o.wait_filename_id)
                            , (16, o.wait_filepath_id), (16, o.wait_resource_id), (16, o.last_wait_type_id), (16, o.wait_type_id), (16, o.task_wait_type_id), (16, o.req_mode_id)
                            , (16, o.tran_name_id), (16, o.resource_type_id), (16, o.resource_subtype_id), (16, o.resource_descr_id), (16, o.host_name_id), (16, o.program_name_id)
                            , (16, o.client_interface_id), (16, o.login_name_id), (16, o.net_transport_id), (16, o.protocol_type_id), (16, o.encrypt_option_id), (16, o.auth_scheme_id)
                            , (16, o.client_net_addr_id), (16, o.local_net_addr_id), (16, o.error_message_id), (1, o.sqltextid), (3, o.qplanid)) v (ref_objid, ref_id)
          where  v.ref_id > 0
          group by v.ref_objid, v.ref_id
          union all
          select c.ref_objid, c.ref_id, -c.n from @c c) x
   group by x.ref_objid, x.ref_id
   having sum(x.n) <> 0;
   insert SqlBLT.ref_counts (objid, ref_objid, ref_id, ref_count)
   select 6, d.ref_objid, d.ref_id, 0 from @d d
   where  d.n > 0 and not exists (select 1 from SqlBLT.ref_counts x with (updlock, holdlock, forceseek) where x.objid = 6 and x.ref_objid = d.ref_objid and x.ref_id = d.ref_id);
   update x set x.ref_count += d.n from @d d join SqlBLT.ref_counts x with (forceseek) on x.objid = 6 and x.ref_objid = d.ref_objid and x.ref_id = d.ref_id;
   if exists (select 1 from @d where n < 0)
      delete x from @d d join SqlBLT.ref_counts x with (forceseek) on x.objid = 6 and x.ref_objid = d.ref_objid and x.ref_id = d.ref_id where d.n < 0 and x.ref_count <= 0;
end;
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.load_sessions';
/*[[ SqlBLT.Collect ]]
/* SqlBLT.Collect
   Samples blocked requests (B), their head blockers (T) and long-running requests (L), resolves waited resources, fetches
   text and plans, stores the missing index recommendations of SQL Server for the rows' queries and the attributes of their plans, computes each row's increments,
   and writes the poll into the SqlBLT tables. A parameter that is not passed
   takes its value from SqlBLT.config_setting (procedure_name Collect), read at every execution. */
create procedure SqlBLT.Collect
   @WaitTimeFilterMS           bigint = null    /* a blocking hierarchy is kept, with all its sessions, when one of its B rows has waited longer than this; L = user requests older than this */
 , @PageIOLatchLookupBudgetMS  int    = null    /* per run: page lookups of PAGEIOLATCH rows beyond this are skipped (pass p2); 0 = none */
 , @MaxSleepingBatchChars      int    = null    /* text kept for a sleeping T row, whose only text is its whole most recent batch */
 , @KeepDatabaseNames          bit    = null    /* text and plan templates: 1 = database names stay, 0 = each database name becomes ? (system databases stay) */
 , @KeepSchemaNames            bit    = null    /* text and plan templates: 1 = schema names stay, 0 = each schema name becomes ? (dbo, sys and INFORMATION_SCHEMA stay) */
 , @KeepObjectNames            bit    = null    /* text and plan templates: 1 = object names stay, 0 = each table, view, function, procedure and index name becomes ? (sys objects and sp_/xp_ names stay) */
 , @ParseSqlText               bit    = null    /* statement texts: 1 = each text is de-parameterised and stored as its template, 0 = the SQL parser is not run and each distinct text as captured is a statement of its own */
 , @StoreSqlTextSample         bit    = null    /* statement texts: 1 = the text as captured is stored (with @ParseSqlText = 1: the first original text of each template, as a sample), 0 = it is not stored */
 , @QPlanStatementText         tinyint = null   /* plan template: 0 = remove the statement text, 1 = keep the original statement text, 2 = keep the parsed statement text */
 , @QPlanKeepMissingIndexes    bit    = null    /* plan template: 0 = MissingIndexes removed, 1 = kept with Impact set to 0 */
 , @ParseQPlans                bit    = null    /* query plans: 1 = each plan is de-parameterised and stored as its template, 0 = the plan parser is not run and each distinct plan fetched is a plan of its own (with @QPlanSkipStorageOfKnownHashes = 1 a plan is not stored when its query_plan_hash already has one) */
 , @StoreQPlanSample           bit    = null    /* query plans: 1 = the plan as captured is stored (with @ParseQPlans = 1: the first original plan of each template, as a sample), 0 = it is not stored */
 , @QPlanSkipStorageOfKnownHashes bit = null    /* plan storage: 1 = a statement whose query_plan_hash already has a template is not parsed or stored again and its rows map to that template, 0 = every distinct plan fetched is stored, keyed by its raw hash */
 , @MaxPollGapSeconds          int    = null    /* increments: a poll's window is the time since the previous poll, at most this many seconds; a row's increments are its request's and statement's work in the window */
 , @CaptureMissingIndexes      bit    = null    /* missing index recommendations of SQL Server for the queries of the requests captured: 1 = they are stored (SQL Server 2019 and later: read from sys.dm_db_missing_index_group_stats_query at every poll; before it: read from each plan a poll fetches), 0 = they are not read */
 , @QPlanLogAttributes         bit    = null    /* attributes of the query plans (warnings of the query optimizer, forced plan, plan guide, compile time and memory): 1 = the plan of every request captured is fetched at every poll and its attributes are logged, 0 = they are not logged and a plan is fetched only to be stored */
as
begin
set nocount on;
set lock_timeout 1000;
/* the settings: a parameter that is not passed takes its value from SqlBLT.config_setting */
select @WaitTimeFilterMS = isnull(@WaitTimeFilterMS, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'WaitTimeFilterMS'))
     , @PageIOLatchLookupBudgetMS = isnull(@PageIOLatchLookupBudgetMS, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'PageIOLatchLookupBudgetMS'))
     , @MaxSleepingBatchChars = isnull(@MaxSleepingBatchChars, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'MaxSleepingBatchChars'))
     , @KeepDatabaseNames = isnull(@KeepDatabaseNames, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'KeepDatabaseNames'))
     , @KeepSchemaNames = isnull(@KeepSchemaNames, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'KeepSchemaNames'))
     , @KeepObjectNames = isnull(@KeepObjectNames, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'KeepObjectNames'))
     , @ParseSqlText = isnull(@ParseSqlText, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'ParseSqlText'))
     , @StoreSqlTextSample = isnull(@StoreSqlTextSample, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'StoreSqlTextSample'))
     , @QPlanStatementText = isnull(@QPlanStatementText, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'QPlanStatementText'))
     , @QPlanKeepMissingIndexes = isnull(@QPlanKeepMissingIndexes, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'QPlanKeepMissingIndexes'))
     , @ParseQPlans = isnull(@ParseQPlans, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'ParseQPlans'))
     , @StoreQPlanSample = isnull(@StoreQPlanSample, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'StoreQPlanSample'))
     , @QPlanSkipStorageOfKnownHashes = isnull(@QPlanSkipStorageOfKnownHashes, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'QPlanSkipStorageOfKnownHashes'))
     , @MaxPollGapSeconds = isnull(@MaxPollGapSeconds, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'MaxPollGapSeconds'))
     , @CaptureMissingIndexes = isnull(@CaptureMissingIndexes, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'CaptureMissingIndexes'))
     , @QPlanLogAttributes = isnull(@QPlanLogAttributes, (select value from SqlBLT.config_setting where procedure_name = N'Collect' and setting_name = N'QPlanLogAttributes'));
if @WaitTimeFilterMS is null or @PageIOLatchLookupBudgetMS is null or @MaxSleepingBatchChars is null or @KeepDatabaseNames is null or @KeepSchemaNames is null or @KeepObjectNames is null
   or @ParseSqlText is null or @StoreSqlTextSample is null or @QPlanStatementText is null or @QPlanKeepMissingIndexes is null or @ParseQPlans is null or @StoreQPlanSample is null
   or @QPlanSkipStorageOfKnownHashes is null or @MaxPollGapSeconds is null or @CaptureMissingIndexes is null or @QPlanLogAttributes is null
begin
   raiserror('SqlBLT.Collect: a parameter that is not passed takes its value from SqlBLT.config_setting, which must hold a row for each of the 16 parameters (procedure_name Collect)', 16, 1);
   return;
end
if @QPlanStatementText not in (0, 1, 2) or isnull(@MaxPollGapSeconds, 0) < 1
begin
   raiserror('SqlBLT.Collect: @QPlanStatementText takes 0, 1 or 2; @MaxPollGapSeconds 1 or more', 16, 1);
   return;
end
declare @ProductVersion   varchar(32) = convert(varchar(32), serverproperty('ProductVersion'));
declare @SQLMajorVersion  int         = convert(int, left(@ProductVersion, charindex('.', @ProductVersion + '.') - 1));
declare @EngineEdition    int         = convert(int, serverproperty('EngineEdition'));          /* 5 = Azure SQL Database, 8 = Managed Instance */
declare @HasPageInfo      bit         = case when @EngineEdition in (5, 8) or @SQLMajorVersion >= 15 then 1 else 0 end;
declare @CanDbccPage      bit         = case when @EngineEdition not in (5, 8) and @SQLMajorVersion < 15
                                             and isnull(is_srvrolemember('sysadmin'), 0) = 1 then 1 else 0 end;

if object_id('tempdb..#blocked')  is not null drop table #blocked;
if object_id('tempdb..#process')  is not null drop table #process;
if object_id('tempdb..#session')  is not null drop table #session;
if object_id('tempdb..#resource') is not null drop table #resource;
if object_id('tempdb..#error')    is not null drop table #error;
if object_id('tempdb..#page')     is not null drop table #page;

create table #session (
   id                            integer         not null identity(1, 1) primary key clustered
 , BLT                           char     (   1) collate database_default not null
 , now                           datetime2       not null
 , session_id                    smallint            null
 , blocking_session_id           smallint            null
 , top_session_id                integer             null
 , req_elapsed_ms                bigint              null
 , wait_time                     bigint              null
 , req_cpu_time                  bigint              null
 , req_logical_reads             bigint              null
 , req_reads                     bigint              null
 , req_writes                    bigint              null
 , memory_usage                  bigint              null
 , last_wait_type                nvarchar ( 256) collate database_default     null
 , command_sysprocesses          nvarchar ( 256) collate database_default     null
 , last_req_end_time             datetime2           null
 , last_req_start_time           datetime2           null
 , wait_resource                 nvarchar ( 256) collate database_default     null
 , wait_type                     nvarchar ( 256) collate database_default     null
 , task_wait_type                nvarchar (  60) collate database_default     null   /* the waiting task's own wait (CX waits hide the child's wait on the request) */
 , task_wait_ms                  bigint              null
 , is_user_process               bit                 null
 , percent_complete              decimal  (5, 2)     null
 , est_completion_time           bigint              null
 , req_status                    nvarchar ( 256) collate database_default     null
 , req_mode                      nvarchar ( 256) collate database_default     null
 , command                       nvarchar ( 256) collate database_default     null
 , tran_begin_time               datetime2           null
 , ms_since_tran_begin_time      bigint              null
 , tran_name                     nvarchar (  32) collate database_default     null   /* sys.dm_tran_active_transactions.name of the earliest user transaction */
 , is_implicit_tran              bit                 null
 , resource_type                 nvarchar ( 256) collate database_default     null
 , resource_subtype              nvarchar ( 256) collate database_default     null
 , resource_database_id          integer             null
 , resource_description          nvarchar (3072) collate database_default     null
 , resource_associated_entity_id bigint              null
 , resource_lock_partition       integer             null
 , statement_start_offset        integer             null
 , statement_end_offset          integer             null
 , session_status                nvarchar ( 512) collate database_default     null
 , query_hash                    binary   (   8)     null
 , query_plan_hash               binary   (   8)     null
 , sql_handle                    varbinary(  64)     null
 , database_id                   integer             null
 , host_name                     nvarchar ( 256) collate database_default     null
 , program_name                  nvarchar ( 256) collate database_default     null
 , host_process_id               integer             null
 , client_version                bigint              null
 , client_interface_name         nvarchar ( 256) collate database_default     null
 , login_name                    nvarchar ( 256) collate database_default     null
 , tran_isolation_level          smallint            null
 , lock_timeout                  integer             null
 , deadlock_priority             integer             null
 , auth_database_id              integer             null
 , open_tran_count               integer             null
 , connect_time                  datetime            null
 , net_transport                 nvarchar ( 256) collate database_default     null
 , protocol_type                 nvarchar ( 256) collate database_default     null
 , protocol_version              integer             null
 , encrypt_option                nvarchar ( 256) collate database_default     null
 , auth_scheme                   nvarchar ( 256) collate database_default     null
 , node_affinity                 smallint            null
 , conn_packet_reads             bigint              null
 , conn_packet_writes            bigint              null
 , conn_last_read                datetime2           null
 , conn_last_write               datetime2           null
 , net_packet_size               integer             null
 , client_net_address            nvarchar ( 256) collate database_default     null
 , client_tcp_port               integer             null
 , local_net_address             nvarchar ( 256) collate database_default     null
 , local_tcp_port                integer             null
 , secs_since_last_req_end       bigint              null
 , wait_dbid                     bigint              null
 , wait_dbname                   nvarchar ( 512) collate database_default     null
 , wait_schname                  nvarchar ( 512) collate database_default     null
 , wait_objname                  nvarchar ( 512) collate database_default     null
 , wait_filename                 nvarchar ( 512) collate database_default     null
 , wait_filepath                 nvarchar (2000) collate database_default     null
 , wait_object_id                bigint              null
 , wait_object_type              nvarchar ( 256) collate database_default     null
 , wait_index_id                 integer             null   /* index of the contended partition, where the resource gives one */
 , wait_indexname                sysname collate database_default             null
 , wait_partition_number         integer             null
 , wait_file_id                  bigint              null
 , waittype                      binary   (   2)     null
   /* query plan key ('0x' + hex of query_plan_hash) and plan handle, for the agent's cache */
 , qplan_key                     char     (  18) collate database_default     null
 , plan_handle                   varbinary(  64)     null
 , request_id                    integer             null   /* not returned; for sys.dm_exec_input_buffer */
 , sqltext_chash                 varchar  (  88) collate database_default     null   /* from the cache section */
 , qplan_chash                   varchar  (  88) collate database_default     null
 , sqltext_source                char     (   1) collate database_default     null   /* S statement by offsets, B batch or module text by sql_handle, I input buffer (also the fallback when the handle gives no text), N no sql_handle and no input buffer */
 , sqltext_objname               nvarchar ( 512) collate database_default     null   /* schema.name of the module behind an object handle */
 , isdbccpage                    tinyint             null   /* 1 = DBCC PAGE lookup, 2 = sys.dm_db_page_info lookup */
 , qplan_att_id                  integer             null   /* from the plan attributes: ref_qplan_attribute.qplan_att_id */
 , qplan_time_id                 integer             null   /* ref_qplan_time.qplan_time_id */
);

/* Parsing helpers, one row per #session row */
create table #resource (
   id            integer         not null primary key clustered
 , tok           nvarchar ( 256) collate database_default     null   /* first token of resource_description */
 , v_dbid        nvarchar ( 256) collate database_default     null   /* attribute values from resource_description */
 , v_mode        nvarchar ( 256) collate database_default     null
 , v_fileid      nvarchar ( 256) collate database_default     null
 , v_pageid      nvarchar ( 256) collate database_default     null
 , v_assoc       nvarchar ( 256) collate database_default     null
 , v_objid       nvarchar ( 256) collate database_default     null
 , v_hobtid      nvarchar ( 256) collate database_default     null
 , v_sub         nvarchar ( 256) collate database_default     null
 , v_part        nvarchar ( 256) collate database_default     null
 , v_auid        nvarchar ( 256) collate database_default     null
 , v_dbid_n      bigint              null   /* the same attribute values as numbers (null when not numeric) */
 , v_fileid_n    bigint              null
 , v_pageid_n    bigint              null
 , v_assoc_n     bigint              null
 , v_objid_n     bigint              null
 , v_hobtid_n    bigint              null
 , v_part_n      bigint              null
 , v_auid_n      bigint              null
 , wr_parse      nvarchar ( 256) collate database_default     null   /* wait_resource (or embedded XACT resource) to parse */
 , wr_prefix     nvarchar (  32) collate database_default     null
 , wr_body       nvarchar ( 256) collate database_default     null
 , wr_s1         nvarchar ( 256) collate database_default     null   /* colon-separated parts as text */
 , wr_s2         nvarchar ( 256) collate database_default     null
 , wr_s3         nvarchar ( 256) collate database_default     null
 , wr_n1         bigint              null   /* the same parts as numbers (null when not numeric) */
 , wr_n2         bigint              null
 , wr_n3         bigint              null
 , wr_type       nvarchar (  32) collate database_default     null   /* resource type implied by wr_prefix */
 , res_file_id   bigint              null   /* ids to resolve */
 , res_page_id   bigint              null
 , res_hobt_id   bigint              null
 , res_object_id bigint              null
 , res_au_id     bigint              null
 , xact_dbid     integer             null   /* database id of an XACT token, kept when it embeds no resource */
);

create table #error (
   id             integer        not null identity(1, 1)
 , pass           char     (  2) collate database_default not null   /* p1 page lookup, p2 page lookup skipped (budget), h1 hobt, a1 allocation unit, o1 object, f1 file, n1 names batch, s1 database skipped, i1 input buffer, v1 version below 2016, m1 missing index recommendations, a1 plan attributes */
 , dbid           integer            null
 , error_number   integer            null
 , error_message  nvarchar (2048) collate database_default    null
 , session_row_id integer            null   /* #session.id of the output row the failure applies to */
 , session_id     integer            null   /* with BLT and now: the key of that row in the returned dataset */
 , BLT            char     (  1) collate database_default     null
 , now            datetime2          null
);

create table #page (ParentObject varchar(1024) collate database_default null, Object varchar(1024) collate database_default null, Field varchar(1024) collate database_default null, Value varchar(1024) collate database_default null);

/* ===== SECTION: CLASSIFICATION ===== */

/* Blocked requests (B), their head blockers (T) and long-running requests (L), from one read of sys.dm_exec_requests that
   writes each selected request once, with every column of the request: a session is B or T, or else L. */
create table #blocked (
   id                  integer  not null identity(1, 1)
 , BLT                 char (1) collate database_default not null
 , top_session_id      integer  not null
 , session_id          integer  not null
 , request_id          integer      null   /* NULL for a T row whose session has no request (sleeping blocker) */
 , long_running        bit      not null   /* the L test: a user request older than @WaitTimeFilterMS, whatever its class */
 , blocking_session_id integer      null
 , wait_time           bigint       null
 , wait_type           nvarchar(60) collate database_default     null
 , wait_resource       nvarchar(256) collate database_default    null
 , last_wait_type      nvarchar(60) collate database_default     null
 , cpu_time            int              null
 , logical_reads       bigint           null
 , reads               bigint           null
 , writes              bigint           null
 , percent_complete    real             null
 , estimated_completion_time bigint     null
 , status              nvarchar(30) collate database_default     null
 , start_time          datetime         null
 , command             nvarchar(32) collate database_default     null
 , statement_start_offset int          null
 , statement_end_offset int            null
 , query_hash          binary(8)        null
 , query_plan_hash     binary(8)        null
 , sql_handle          varbinary(64)    null
 , plan_handle         varbinary(64)    null
);

declare @now datetime2 = getdate();
declare @t0 datetime2 = sysdatetime(), @t1 datetime2, @t2 datetime2, @t3 datetime2, @t4 datetime2;   /* phase boundaries */
declare @tp0 datetime2, @tp1 datetime2, @u0 datetime2, @u1 datetime2, @u2 datetime2, @u3 datetime2, @u4 datetime2, @u5 datetime2, @u6 datetime2, @u7 datetime2;   /* fetch and output phase boundaries */
declare @plans_fetched int = 0, @plans_skipped int = 0, @texts_parsed int = 0, @text_chars int = 0, @plans_parsed int = 0, @plan_chars int = 0, @plan_chars_max int = 0, @ms_plan_parse_max int = 0;

declare @since datetime2 = dateadd(millisecond, -(@WaitTimeFilterMS % 1000), dateadd(second, -(@WaitTimeFilterMS / 1000), @now));   /* the L test: started before this */

/* The one read of sys.dm_exec_requests. Each request is read with the key of its own session (ref 0) and, when it is blocked,
   with the key of its blocker (ref 1), so that a window over the key tells in the same read whether the request's session
   blocks another request (blocks = 1). A request is blocked when blocking_session_id is neither 0 nor its own session (a
   parallel self-reference). Written: every blocked request (B), every request of a session that blocks another and is not
   itself blocked (T), and every other request that passes the L test (L). top_session_id of a B row is assigned below */
insert #blocked (BLT, top_session_id, session_id, request_id, long_running, blocking_session_id, wait_time, wait_type, wait_resource
              , last_wait_type, cpu_time, logical_reads, reads, writes, percent_complete, estimated_completion_time, status, start_time, command
              , statement_start_offset, statement_end_offset, query_hash, query_plan_hash, sql_handle, plan_handle)
select case when b.blocked = 1 then 'B' when x.blocks = 1 then 'T' else 'L' end
     , case when b.blocked = 0 and x.blocks = 1 then x.session_id else 0 end
     , x.session_id, x.request_id, l.long_running, x.blocking_session_id, x.wait_time, x.wait_type, x.wait_resource
     , x.last_wait_type, x.cpu_time, x.logical_reads, x.reads, x.writes, x.percent_complete, x.estimated_completion_time, x.status, x.start_time, x.command
     , x.statement_start_offset, x.statement_end_offset, x.query_hash, x.query_plan_hash, x.sql_handle, x.plan_handle
from        (select r.session_id, r.request_id, r.blocking_session_id, r.wait_time, r.wait_type, r.wait_resource
                  , r.last_wait_type, r.cpu_time, r.logical_reads, r.reads, r.writes, r.percent_complete, r.estimated_completion_time, r.status, r.start_time, r.command
                  , r.statement_start_offset, r.statement_end_offset, r.query_hash, r.query_plan_hash, r.sql_handle, r.plan_handle
                  , k.ref, blocks = max(k.ref) over (partition by k.session_id)
             from   sys.dm_exec_requests r
             cross apply (select 0, r.session_id union all select 1, r.blocking_session_id where r.blocking_session_id <> 0 and r.blocking_session_id <> r.session_id) k (ref, session_id)) x
left join   sys.dm_exec_sessions s on s.session_id = x.session_id
cross apply (select blocked = case when x.blocking_session_id <> 0 and x.blocking_session_id <> x.session_id then 1 else 0 end) b
cross apply (select long_running = case when x.start_time < @since and s.is_user_process = 1 and x.session_id <> @@spid
                                         and isnull(x.wait_type, '')    not in ('TRACEWRITE', 'SP_SERVER_DIAGNOSTICS_SLEEP', 'XE_LIVE_TARGET_TVF', 'XE_TIMER_EVENT', 'BROKER_RECEIVE_WAITFOR', 'WAITFOR')
                                         and isnull(s.program_name, '') not like 'SQL Server Profiler%' and isnull(s.program_name, '') not like 'DatabaseMail%'
                                         and isnull(x.command, '')      not like 'BRKR%' and isnull(x.command, '') not like 'XE%'
                                         and isnull(x.command, '')      not like 'WAITFOR%' and isnull(x.command, '') not like 'RESOURCE MONITOR%' then 1 else 0 end) l
where       x.ref = 0
  and      (b.blocked = 1 or x.blocks = 1 or l.long_running = 1);

/* T rows without a request: the blockers of B rows that have no request of their own (a sleeping session, or -2 to -5),
   from the B rows */
insert #blocked (BLT, top_session_id, session_id, long_running)
select distinct 'T', b.blocking_session_id, b.blocking_session_id, 0
from   #blocked b
where  b.BLT = 'B'
  and  not exists (select 1 from #blocked x where x.session_id = b.blocking_session_id);

/* Assign each B row the T session at the head of its chain */
;with chain as
    (select t.session_id, top_session_id = t.session_id, lvl = 0
     from   #blocked t
     where  t.BLT = 'T'
     union all
     select b.session_id, ch.top_session_id, ch.lvl + 1
     from   chain ch
     join   #blocked b on b.BLT = 'B' and b.blocking_session_id = ch.session_id
     where  ch.lvl < 64)
update b
set    top_session_id = ch.top_session_id
from   #blocked b
join   (select session_id, top_session_id, rn = row_number() over (partition by session_id order by lvl)
        from   chain
        where  lvl > 0) ch on ch.session_id = b.session_id and ch.rn = 1
where  b.BLT = 'B'
option (maxrecursion 100);

/* B rows that reach no T (a blocking cycle, i.e. a deadlock in progress) are counted for the run row and are not reported as B rows */
declare @cycles int = (select count(*) from #blocked where BLT = 'B' and top_session_id = 0);

/* A blocking hierarchy, a T row and the B rows it heads, is retained when one of its B rows has waited longer than
   @WaitTimeFilterMS, with all its rows whatever their own waits. A B or T row of a hierarchy that is not retained, or a B row
   of a cycle, becomes an L row when it passes the L test and is discarded otherwise */
update c
set    BLT = 'L', top_session_id = 0
from   #blocked c
where  c.BLT <> 'L'
  and  c.long_running = 1
  and  not exists (select 1 from #blocked k where k.BLT = 'B' and k.top_session_id = c.top_session_id and k.top_session_id <> 0 and k.wait_time > @WaitTimeFilterMS);

delete c
from   #blocked c
where  c.BLT <> 'L'
  and  not exists (select 1 from #blocked k where k.BLT = 'B' and k.top_session_id = c.top_session_id and k.top_session_id <> 0 and k.wait_time > @WaitTimeFilterMS);

set @t1 = sysdatetime();   /* classification done */

/* Legacy columns still read from sys.sysprocesses, for the selected sessions only (ecid 0): one row per request, so a session
   with several requests (multiple active result sets) has several */
select spid, request_id, cmd, waittype, dbid, open_tran
into   #process
from   sys.sysprocesses
where  ecid = 0
  and  spid in (select session_id from #blocked);

/* Connections, transactions and waiting tasks of the selected sessions, read once each */
if object_id('tempdb..#conn') is not null drop table #conn;
if object_id('tempdb..#tran') is not null drop table #tran;
if object_id('tempdb..#wt')   is not null drop table #wt;

select cn.*
into   #conn
from   sys.dm_exec_connections cn
where  cn.session_id in (select session_id from #blocked);

select st.session_id, st.transaction_id, st.is_user_transaction, tran_name = at.name, tran_begin = at.transaction_begin_time
     , tbt = (select min(dt.database_transaction_begin_time) from sys.dm_tran_database_transactions dt
              where  dt.transaction_id = st.transaction_id and dt.database_transaction_begin_time is not null)
into   #tran
from   sys.dm_tran_session_transactions st
left join sys.dm_tran_active_transactions at on at.transaction_id = st.transaction_id
where  st.session_id in (select session_id from #blocked);

select w.session_id, w.blocking_session_id, w.wait_type, w.wait_duration_ms, w.resource_description
into   #wt
from   sys.dm_os_waiting_tasks w
where  w.session_id in (select session_id from #blocked);

insert #session (
   BLT, now, session_id, blocking_session_id, top_session_id, wait_type, wait_resource, last_wait_type , is_user_process, req_cpu_time, req_logical_reads, req_reads, req_writes, wait_time, memory_usage
 , percent_complete, est_completion_time, req_status, req_elapsed_ms, command, statement_start_offset
 , statement_end_offset, session_status, host_name, program_name, host_process_id, client_version
 , client_interface_name, login_name, last_req_end_time, last_req_start_time
 , tran_isolation_level, lock_timeout, deadlock_priority, connect_time, net_transport, protocol_type
 , protocol_version, encrypt_option, auth_scheme, node_affinity, conn_packet_reads, conn_packet_writes
 , conn_last_read, conn_last_write, net_packet_size, client_net_address, client_tcp_port
 , local_net_address, local_tcp_port, command_sysprocesses, waittype
 , query_hash, query_plan_hash, sql_handle, plan_handle, request_id)
select      BLT                     = c.BLT
          , now                     = @now
          , session_id              = c.session_id
          , blocking_session_id     = c.blocking_session_id
          , top_session_id          = c.top_session_id
          , wait_type               = c.wait_type
          , wait_resource           = c.wait_resource
          , last_wait_type          = c.last_wait_type
          , is_user_process         = s.is_user_process
          , req_cpu_time            = c.cpu_time
          , req_logical_reads       = c.logical_reads
          , req_reads               = c.reads
          , req_writes              = c.writes
          , wait_time               = c.wait_time
          , memory_usage            = s.memory_usage
          , percent_complete        = convert(decimal(5, 2), c.percent_complete)
          , est_completion_time     = c.estimated_completion_time
          , req_status              = left(c.status, 256)
          , req_elapsed_ms          = case when c.start_time is null then null when c.start_time > @now then 0
                                           else convert(bigint, datediff(second, c.start_time, @now)) * 1000
                                              + datediff(millisecond, dateadd(second, datediff(second, c.start_time, @now), c.start_time), @now) end
          , command                 = c.command
          , statement_start_offset  = c.statement_start_offset
          , statement_end_offset    = c.statement_end_offset
          , session_status          = s.status
          , host_name               = s.host_name
          , program_name            = s.program_name
          , host_process_id         = s.host_process_id
          , client_version          = s.client_version
          , client_interface_name   = s.client_interface_name
          , login_name              = s.login_name
          , last_req_end_time       = s.last_request_end_time
          , last_req_start_time     = s.last_request_start_time
          , tran_isolation_level    = s.transaction_isolation_level
          , lock_timeout            = s.lock_timeout
          , deadlock_priority       = s.deadlock_priority
          , connect_time            = cn.connect_time
          , net_transport           = cn.net_transport
          , protocol_type           = cn.protocol_type
          , protocol_version        = cn.protocol_version
          , encrypt_option          = cn.encrypt_option
          , auth_scheme             = cn.auth_scheme
          , node_affinity           = cn.node_affinity
          , conn_packet_reads       = cn.num_reads
          , conn_packet_writes      = cn.num_writes
          , conn_last_read          = cn.last_read
          , conn_last_write         = cn.last_write
          , net_packet_size         = cn.net_packet_size
          , client_net_address      = cn.client_net_address
          , client_tcp_port         = cn.client_tcp_port
          , local_net_address       = cn.local_net_address
          , local_tcp_port          = cn.local_tcp_port
          , command_sysprocesses    = sp.cmd
          , waittype                = sp.waittype
          , query_hash              = c.query_hash
          , query_plan_hash         = c.query_plan_hash
          , sql_handle              = h.sql_handle
          , plan_handle             = c.plan_handle
          , request_id              = c.request_id
from        #blocked c
left join   sys.dm_exec_sessions s on s.session_id = c.session_id
outer apply (select top (1) cn.* from #conn cn where cn.session_id = c.session_id order by cn.connect_time desc) cn
cross apply (select sql_handle = isnull(c.sql_handle, cn.most_recent_sql_handle)) h
outer apply (select top (1) sp.cmd, sp.waittype from #process sp where sp.spid = c.session_id and (c.request_id is null or sp.request_id = c.request_id) order by sp.request_id) sp;

/* Connected database and open transaction count: sys.dm_exec_sessions has them from 2012; sys.sysprocesses before that */
if @SQLMajorVersion >= 11
   exec sp_executesql N'update p
                        set    database_id = s.database_id, auth_database_id = s.authenticating_database_id, open_tran_count = s.open_transaction_count
                        from   #session p
                        join   sys.dm_exec_sessions s on s.session_id = p.session_id;';
else
   update p
   set    database_id = sp.dbid, open_tran_count = sp.open_tran
   from   #session p
   join   #process sp on sp.spid = p.session_id;

/* SQL Agent job steps: the job's name in place of its id in the program name, which Agent writes as
   "SQLAgent - TSQL JobStep (Job 0x<the job id as binary(16)> : Step <n>)"; the rest of the name stays as Agent wrote it. Read from
   msdb.dbo.sysjobs where msdb can be read (not in Azure SQL Database); a job that is gone, or an id that is not 32 hex digits, keeps its id */
if exists (select 1 from #session where program_name like N'SQLAgent - %(Job 0x% : Step %)')
   and convert(int, serverproperty('EngineEdition')) <> 5 and has_perms_by_name(N'msdb.dbo.sysjobs', N'OBJECT', N'SELECT') = 1
   exec sp_executesql N'update      p
                        set         program_name = left(stuff(p.program_name, k.at, 34, j.name collate database_default), 256)
                        from        #session p
                        cross apply (select at = charindex(N''(Job 0x'', p.program_name) + 5) k
                        cross apply (select job_id = case when substring(p.program_name, k.at, 34) collate Latin1_General_BIN like N''0x'' + replicate(N''[0-9A-Fa-f]'', 32)
                                                           and substring(p.program_name, k.at + 34, 3) = N'' : ''
                                                          then convert(uniqueidentifier, convert(binary(16), substring(p.program_name, k.at, 34), 1)) end) i
                        join        msdb.dbo.sysjobs j on j.job_id = i.job_id
                        where       p.program_name like N''SQLAgent - %(Job 0x% : Step %)'';';

update p
set    secs_since_last_req_end = case when p.last_req_end_time > @now then 0 else datediff(second, p.last_req_end_time, @now) end   /* NULL without a completed request; 0 for one that ended during the poll */
from   #session p;

/* Earliest open transaction of the session; the name of its earliest user transaction tells an implicit transaction */
update      p
set         tran_begin_time          = x.tbt
          , ms_since_tran_begin_time = convert(bigint, datediff(second, x.tbt, @now)) * 1000
                                     + datediff(millisecond, dateadd(second, datediff(second, x.tbt, @now), x.tbt), @now)
          , tran_name                = n.tran_name
          , is_implicit_tran         = case when n.tran_name = N'implicit_transaction' then 1 when n.tran_name is not null then 0 end
from        #session p
cross apply (select tbt = min(t.tbt) from #tran t where t.session_id = p.session_id and t.tbt is not null) x
outer apply (select top (1) t.tran_name from #tran t where t.session_id = p.session_id and t.is_user_transaction = 1 order by t.tran_begin) n
where       x.tbt is not null;

/* Waiting task. A blocked session can have several waiting tasks, so B rows are matched on the blocker as well;
   a task with a description wins, then a lock wait over any other and any other over an exchange wait, then the longest */
update      p
set         resource_description = w.resource_description
          , task_wait_type       = w.wait_type
          , task_wait_ms         = w.wait_duration_ms
from        #session p
cross apply (select top (1) w.resource_description, w.wait_type, w.wait_duration_ms
             from   #wt w
             where  w.session_id = p.session_id
               and (p.BLT <> 'B' or w.blocking_session_id = p.blocking_session_id)
             order by case when w.resource_description is null then 1 else 0 end
                    , case when w.wait_type like 'LCK%' then 0 when w.wait_type like 'CX%' then 2 else 1 end
                    , w.wait_duration_ms desc) w
where       p.session_id > 0;

/* ===== SECTION: QUERY PLANS ===== */

/* qplan_key on every row with a request that has a cached plan; no plan text is read */
update #session
set    qplan_key = '0x' + convert(char(16), query_plan_hash, 2)
where  query_plan_hash is not null and query_plan_hash <> 0x0000000000000000;

set @t2 = sysdatetime();   /* detail read done */

/* ===== SECTION: RESOURCE PARSING ===== */

insert #resource (id) select id from #session;

/* resource_description: "<type> name=value name=value ..." (locks), or "db:file:page" (page latches) */
update      r
set         tok      = x.tok
          , v_dbid   = v.v_dbid
          , v_mode   = v.v_mode
          , v_fileid = v.v_fileid
          , v_pageid = v.v_pageid
          , v_assoc  = v.v_assoc
          , v_objid  = v.v_objid
          , v_hobtid = v.v_hobtid
          , v_sub    = v.v_sub
          , v_part   = v.v_part
          , v_auid   = v.v_auid
from        #resource r
join        #session p on p.id = r.id
cross apply (select d = ' ' + ltrim(rtrim(p.resource_description)) + ' ') x0
cross apply (select d = x0.d, tok = substring(x0.d, 2, charindex(' ', x0.d, 2) - 2)) x
cross apply (select i_dbid   = charindex(' dbid=',               x.d)
                  , i_mode   = charindex(' mode=',               x.d)
                  , i_fileid = charindex(' fileid=',             x.d)
                  , i_pageid = charindex(' pageid=',             x.d)
                  , i_assoc  = charindex(' associatedObjectId=', x.d)
                  , i_objid  = charindex(' objid=',              x.d)
                  , i_hobtid = charindex(' hobtid=',             x.d)
                  , i_sub    = charindex(' subresource=',        x.d)
                  , i_part   = charindex(' lockPartition=',      x.d)
                  , i_auid   = charindex(' allocunitid=',        x.d)) i
cross apply (select v_dbid   = case when i.i_dbid   > 0 then substring(x.d, i.i_dbid   + 6,  charindex(' ', x.d, i.i_dbid   + 6)  - i.i_dbid   - 6)  end
                  , v_mode   = case when i.i_mode   > 0 then substring(x.d, i.i_mode   + 6,  charindex(' ', x.d, i.i_mode   + 6)  - i.i_mode   - 6)  end
                  , v_fileid = case when i.i_fileid > 0 then substring(x.d, i.i_fileid + 8,  charindex(' ', x.d, i.i_fileid + 8)  - i.i_fileid - 8)  end
                  , v_pageid = case when i.i_pageid > 0 then substring(x.d, i.i_pageid + 8,  charindex(' ', x.d, i.i_pageid + 8)  - i.i_pageid - 8)  end
                  , v_assoc  = case when i.i_assoc  > 0 then substring(x.d, i.i_assoc  + 20, charindex(' ', x.d, i.i_assoc  + 20) - i.i_assoc  - 20) end
                  , v_objid  = case when i.i_objid  > 0 then substring(x.d, i.i_objid  + 7,  charindex(' ', x.d, i.i_objid  + 7)  - i.i_objid  - 7)  end
                  , v_hobtid = case when i.i_hobtid > 0 then substring(x.d, i.i_hobtid + 8,  charindex(' ', x.d, i.i_hobtid + 8)  - i.i_hobtid - 8)  end
                  , v_sub    = case when i.i_sub    > 0 then substring(x.d, i.i_sub    + 13, charindex(' ', x.d, i.i_sub    + 13) - i.i_sub    - 13) end
                  , v_part   = case when i.i_part   > 0 then substring(x.d, i.i_part   + 15, charindex(' ', x.d, i.i_part   + 15) - i.i_part   - 15) end
                  , v_auid   = case when i.i_auid   > 0 then substring(x.d, i.i_auid   + 13, charindex(' ', x.d, i.i_auid   + 13) - i.i_auid   - 13) end) v
where       isnull(ltrim(p.resource_description), '') <> '';

/* Attribute values as numbers; a value that is not an optionally signed integer of at most 18 digits stays null
   (written out per column because try_convert does not exist before SQL Server 2012) */
update      r
set         v_dbid_n   = case when r.v_dbid   not like '%[^0-9]%' and len(r.v_dbid)   between 1 and 18 then convert(bigint, r.v_dbid)   when r.v_dbid   like '-%' and substring(r.v_dbid,   2, 30) not like '%[^0-9]%' and len(r.v_dbid)   between 2 and 19 then convert(bigint, r.v_dbid)   end
          , v_fileid_n = case when r.v_fileid not like '%[^0-9]%' and len(r.v_fileid) between 1 and 18 then convert(bigint, r.v_fileid) when r.v_fileid like '-%' and substring(r.v_fileid, 2, 30) not like '%[^0-9]%' and len(r.v_fileid) between 2 and 19 then convert(bigint, r.v_fileid) end
          , v_pageid_n = case when r.v_pageid not like '%[^0-9]%' and len(r.v_pageid) between 1 and 18 then convert(bigint, r.v_pageid) when r.v_pageid like '-%' and substring(r.v_pageid, 2, 30) not like '%[^0-9]%' and len(r.v_pageid) between 2 and 19 then convert(bigint, r.v_pageid) end
          , v_assoc_n  = case when r.v_assoc  not like '%[^0-9]%' and len(r.v_assoc)  between 1 and 18 then convert(bigint, r.v_assoc)  when r.v_assoc  like '-%' and substring(r.v_assoc,  2, 30) not like '%[^0-9]%' and len(r.v_assoc)  between 2 and 19 then convert(bigint, r.v_assoc)  end
          , v_objid_n  = case when r.v_objid  not like '%[^0-9]%' and len(r.v_objid)  between 1 and 18 then convert(bigint, r.v_objid)  when r.v_objid  like '-%' and substring(r.v_objid,  2, 30) not like '%[^0-9]%' and len(r.v_objid)  between 2 and 19 then convert(bigint, r.v_objid)  end
          , v_hobtid_n = case when r.v_hobtid not like '%[^0-9]%' and len(r.v_hobtid) between 1 and 18 then convert(bigint, r.v_hobtid) when r.v_hobtid like '-%' and substring(r.v_hobtid, 2, 30) not like '%[^0-9]%' and len(r.v_hobtid) between 2 and 19 then convert(bigint, r.v_hobtid) end
          , v_part_n   = case when r.v_part   not like '%[^0-9]%' and len(r.v_part)   between 1 and 18 then convert(bigint, r.v_part)   when r.v_part   like '-%' and substring(r.v_part,   2, 30) not like '%[^0-9]%' and len(r.v_part)   between 2 and 19 then convert(bigint, r.v_part)   end
          , v_auid_n   = case when r.v_auid   not like '%[^0-9]%' and len(r.v_auid)   between 1 and 18 then convert(bigint, r.v_auid)   when r.v_auid   like '-%' and substring(r.v_auid,   2, 30) not like '%[^0-9]%' and len(r.v_auid)   between 2 and 19 then convert(bigint, r.v_auid)   end
from        #resource r
where       r.tok is not null;

update      p
set         resource_type                 = case when r.tok like '%:%' then null else lower(r.tok) end
          , resource_database_id          = case when r.v_dbid_n between -2147483648 and 2147483647 then convert(int, r.v_dbid_n) end
          , resource_associated_entity_id = coalesce(r.v_assoc_n, r.v_objid_n, r.v_hobtid_n, r.v_auid_n)
          , resource_subtype              = r.v_sub
          , resource_lock_partition       = case when r.v_part_n between -2147483648 and 2147483647 then convert(int, r.v_part_n) end
          , req_mode                      = r.v_mode
          , wait_file_id                  = r.v_fileid_n
from        #session p
join        #resource  r on r.id = p.id
where       r.tok is not null;

/* a description of the form "CLASS (address)" (a latch) or "SERVER (SPID=n)" (a linked server) is typed as from wait_resource */
update      p
set         resource_type    = k.kind
          , resource_subtype = isnull(p.resource_subtype, r.tok)
from        #session  p
join        #resource r on r.id = p.id
cross apply (select d = ltrim(rtrim(p.resource_description))) x
cross apply (select kind = case when x.d like '%(SPID=%)%' then 'oledb'
                                when x.d like '% (%)%' and charindex(')', x.d) > charindex('(', x.d) + 1
                                     and substring(x.d, charindex('(', x.d) + 1, charindex(')', x.d) - charindex('(', x.d) - 1) not like '%[^0-9A-Fa-f]%'
                                then 'latch' end) k
where       r.tok is not null and r.tok not like '%:%' and k.kind is not null;

update      r
set         res_file_id   = r.v_fileid_n          , res_page_id   = r.v_pageid_n
          , res_hobt_id   = case when lower(r.tok) in ('keylock', 'pagelock', 'ridlock', 'hobtlock', 'extentlock', 'rowgrouplock') then coalesce(r.v_hobtid_n, r.v_assoc_n) end
          , res_object_id = case when lower(r.tok) = 'objectlock'    then coalesce(r.v_objid_n, r.v_assoc_n) end
          , res_au_id     = case when lower(r.tok) = 'allocunitlock' then r.v_auid_n end
          , wr_parse      = case when r.tok like '%:%' and isnull(ltrim(p.wait_resource), '') = '' then r.tok else p.wait_resource end
from        #resource  r
join        #session p on p.id = r.id
where       r.tok is not null;

update      r
set         wr_parse = p.wait_resource
from        #resource  r
join        #session p on p.id = r.id
where       r.wr_parse is null;

/* XACT: db:xdes:seq <embedded resource>  (optimized locking) -> parse the embedded resource */
update      r
set         wr_parse  = ltrim(substring(x.w, charindex(' ', x.w + ' ') + 1, 256))
          , xact_dbid = case when d.d not like '%[^0-9]%' and len(d.d) between 1 and 9 then convert(int, d.d) end
from        #resource r
cross apply (select w = ltrim(substring(ltrim(r.wr_parse), 6, 256))) x
cross apply (select d = left(x.w, charindex(':', x.w + ':') - 1)) d
where       ltrim(r.wr_parse) like 'XACT:%';

/* wait_resource: "<PREFIX>: n1:n2:n3 ..." or bare "n1:n2:n3"; fills what the description did not give.
   Staged over helper columns (prefix, body, n1..n3) to keep each statement's expression tree small */
update      r
set         wr_prefix = pf.prefix
          , wr_body   = case when pf.prefix = '' then w0.w else ltrim(substring(w0.w, len(pf.prefix) + 2, 256)) end
from        #resource r
cross apply (select w = ltrim(rtrim(r.wr_parse))) w0
cross apply (select prefix = case when left(w0.w, 1) like '[0-9]' then ''
                                  when charindex(':', w0.w) > 0 then upper(left(w0.w, charindex(':', w0.w) - 1))
                                  else '' end) pf
where       isnull(ltrim(r.wr_parse), '') <> '';

update      r
set         wr_s1 = case when c.c1 > 0 then left(b2.body2, c.c1 - 1) else b2.body2 end
          , wr_s2 = case when c.c1 > 0 then substring(b2.body2, c.c1 + 1, case when c.c2 > 0 then c.c2 - c.c1 - 1 else 256 end) end
          , wr_s3 = case when c.c2 > 0 then substring(b2.body2, c.c2 + 1, case when c.c3 > 0 then c.c3 - c.c2 - 1 else 256 end) end
from        #resource r
cross apply (select body2 = left(r.wr_body, charindex(' ', r.wr_body + ' ') - 1)) b2
cross apply (select c1 = charindex(':', b2.body2)) c1
cross apply (select c1 = c1.c1, c2 = case when c1.c1 > 0 then charindex(':', b2.body2, c1.c1 + 1) else 0 end) c2
cross apply (select c1 = c2.c1, c2 = c2.c2, c3 = case when c2.c2 > 0 then charindex(':', b2.body2, c2.c2 + 1) else 0 end) c
where       r.wr_body is not null;

/* METADATA: database_id = n ... */
update      r
set         wr_s1 = substring(r.wr_body, i.i + 14, charindex(' ', r.wr_body + ' ', i.i + 14) - i.i - 14)
from        #resource r
cross apply (select i = charindex('database_id = ', r.wr_body)) i
where       r.wr_prefix = 'METADATA' and i.i > 0;

update      r
set         wr_n1 = case when r.wr_s1 not like '%[^0-9]%' and len(r.wr_s1) between 1 and 18 then convert(bigint, r.wr_s1) when r.wr_s1 like '-%' and substring(r.wr_s1, 2, 30) not like '%[^0-9]%' and len(r.wr_s1) between 2 and 19 then convert(bigint, r.wr_s1) end
          , wr_n2 = case when r.wr_s2 not like '%[^0-9]%' and len(r.wr_s2) between 1 and 18 then convert(bigint, r.wr_s2) when r.wr_s2 like '-%' and substring(r.wr_s2, 2, 30) not like '%[^0-9]%' and len(r.wr_s2) between 2 and 19 then convert(bigint, r.wr_s2) end
          , wr_n3 = case when r.wr_s3 not like '%[^0-9]%' and len(r.wr_s3) between 1 and 18 then convert(bigint, r.wr_s3) when r.wr_s3 like '-%' and substring(r.wr_s3, 2, 30) not like '%[^0-9]%' and len(r.wr_s3) between 2 and 19 then convert(bigint, r.wr_s3) end
from        #resource r
where       r.wr_body is not null;

update      r
set         wr_type = case r.wr_prefix
                           when 'KEY'             then 'keylock'
                           when 'PAGE'            then 'pagelock'
                           when 'PAG'             then 'pagelock'
                           when 'RID'             then 'ridlock'
                           when 'OBJECT'          then 'objectlock'
                           when 'TAB'             then 'objectlock'
                           when 'HOBT'            then 'hobtlock'
                           when 'ALLOCATION_UNIT' then 'allocunitlock'
                           when 'APPLICATION'     then 'applicationlock'
                           when 'DATABASE'        then 'databaselock'
                           when 'DB'              then 'databaselock'
                           when 'FILE'            then 'filelock'
                           when 'FIL'             then 'filelock'
                           when 'EXTENT'          then 'extentlock'
                           when 'EXT'             then 'extentlock'
                           when 'ROWGROUP'        then 'rowgrouplock'
                           when 'METADATA'        then 'metadatalock'
                           when ''                then case when r.wr_n1 > 0 and r.wr_n2 > 0 and r.wr_n3 is not null
                                                            then case when isnull(p.task_wait_type, p.wait_type) like 'PAGE%LATCH%' then 'pagelatch'
                                                                      when isnull(p.task_wait_type, p.wait_type) like 'LCK%' then 'pagelock' else 'pagelatch' end
                                                            when r.wr_parse like '%(SPID=%)%' then 'oledb'
                                                            when r.wr_parse not like '%:%' and r.wr_parse like '%(%)%'
                                                                 and charindex(')', r.wr_parse) > charindex('(', r.wr_parse) + 1
                                                                 and substring(r.wr_parse, charindex('(', r.wr_parse) + 1, charindex(')', r.wr_parse) - charindex('(', r.wr_parse) - 1) not like '%[^0-9A-Fa-f]%'
                                                            then 'latch' end                           end
from        #resource  r
join        #session p on p.id = r.id
where       r.wr_prefix is not null;

update      p
set         resource_type                 = isnull(p.resource_type, r.wr_type)
          , resource_database_id          = isnull(p.resource_database_id, case when r.wr_n1 between 1 and 2147483647 then convert(int, r.wr_n1) end)
          , wait_file_id                  = isnull(p.wait_file_id,  case when r.wr_type in ('pagelock', 'ridlock', 'extentlock', 'pagelatch', 'filelock') then r.wr_n2 end)
          , resource_associated_entity_id = isnull(p.resource_associated_entity_id, case when r.wr_type in ('keylock', 'hobtlock', 'objectlock', 'allocunitlock') then r.wr_n2 end)
          , resource_lock_partition       = isnull(p.resource_lock_partition, case when r.wr_prefix = 'OBJECT' and r.wr_n3 between -2147483648 and 2147483647 then convert(int, r.wr_n3) end)
          , resource_subtype              = isnull(p.resource_subtype
                                                 , case when r.wr_prefix in ('OBJECT', 'TAB', 'HOBT', 'DATABASE', 'APPLICATION') and charindex('[', r.wr_body) > 0 and charindex(']', r.wr_body) > charindex('[', r.wr_body)
                                                        then substring(r.wr_body, charindex('[', r.wr_body) + 1, charindex(']', r.wr_body) - charindex('[', r.wr_body) - 1)
                                                        when r.wr_type in ('latch', 'oledb') then rtrim(left(r.wr_parse, charindex('(', r.wr_parse) - 1)) end)
from        #session p
join        #resource  r on r.id = p.id
where       r.wr_prefix is not null;

update      r
set         res_hobt_id   = isnull(r.res_hobt_id,   case when r.wr_type in ('keylock', 'hobtlock', 'rowgrouplock')                                    then r.wr_n2 end)
          , res_object_id = isnull(r.res_object_id, case when r.wr_type = 'objectlock'                                                  then r.wr_n2 end)
          , res_au_id     = isnull(r.res_au_id,     case when r.wr_type = 'allocunitlock'                                               then r.wr_n2 end)
          , res_file_id   = isnull(r.res_file_id,   case when r.wr_type in ('pagelock', 'ridlock', 'extentlock', 'pagelatch', 'filelock') then r.wr_n2 end)
          , res_page_id   = isnull(r.res_page_id,   case when r.wr_type in ('pagelock', 'ridlock', 'extentlock', 'pagelatch')             then r.wr_n3 end)
from        #resource r
where       r.wr_prefix is not null;

/* METADATA: the object_id = n of the description or of wait_resource */
update      r
set         res_object_id = convert(bigint, n.n)
from        #resource r
join        #session  p on p.id = r.id
cross apply (select s = case when lower(r.tok) = 'metadatalock' then p.resource_description else r.wr_body end) src
cross apply (select i = charindex('object_id = ', src.s)) i
cross apply (select v = substring(src.s, i.i + 12, 20)) v0
cross apply (select n = left(v0.v, patindex('%[^0-9]%', v0.v + 'x') - 1)) n
where       r.res_object_id is null and (lower(r.tok) = 'metadatalock' or r.wr_prefix = 'METADATA')
  and       i.i > 0 and n.n <> '' and len(n.n) <= 10;

/* XACT token without an embedded resource: keep its database id */
update      p
set         resource_database_id = r.xact_dbid
from        #session  p
join        #resource r on r.id = p.id
where       p.resource_database_id is null and r.xact_dbid is not null;

/* ===== SECTION: RESOLUTION ===== */

declare @dbid int, @dbname sysname, @qdb nvarchar(300), @sql nvarchar(max)
      , @rid int, @pfile int, @ppage int, @pobj bigint, @ppart bigint, @psql nvarchar(max)
      , @pageio_ms int = 0, @pio bit, @pskip bit, @pt0 datetime2;   /* PAGEIOLATCH lookup budget */

select @dbid = min(resource_database_id) from #session where resource_database_id > 0;
while @dbid is not null
begin
   set @dbname = db_name(@dbid);

   update #session set wait_dbid = @dbid, wait_dbname = @dbname where resource_database_id = @dbid;

   if @dbid = 32767
   begin
      /* resource database: not accessible, but its objects are visible through master.sys.all_objects. The update is a
         dynamic batch so that the script compiles on Azure SQL Database (EngineEdition 5), where a database qualifier
         is an error; there it is not executed */
      update #session set wait_dbname = N'mssqlsystemresource' where resource_database_id = @dbid;
      if @EngineEdition <> 5
      begin try
         exec sp_executesql N'update p
                              set    wait_object_id = o.object_id, wait_schname = sc.name, wait_objname = o.name, wait_object_type = o.type
                              from   #session p
                              join   #resource  r  on r.id = p.id
                              join   master.sys.all_objects o  with (nolock) on o.object_id = r.res_object_id
                              join   master.sys.schemas     sc with (nolock) on sc.schema_id = o.schema_id
                              where  p.resource_database_id = @dbid and r.res_object_id is not null and p.wait_object_id is null;'
                         , N'@dbid int', @dbid = @dbid;
      end try
      begin catch
         insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
         select 'o1', @dbid, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now from #session p where p.resource_database_id = @dbid;
      end catch
   end
   else if @dbname is not null and has_dbaccess(@dbname) = 1
   begin
      set @qdb = case when @dbid = db_id() then N'' else quotename(@dbname) + N'.' end;   /* the current database is read without a prefix */

      /* Page resources that carry no hobt or object id: look the page up */
      select @rid = min(p.id) from #session p join #resource r on r.id = p.id
      where  p.resource_database_id = @dbid and r.res_file_id > 0 and r.res_page_id is not null and r.res_hobt_id is null and r.res_object_id is null;
      while @rid is not null
      begin
         select @pfile = case when res_file_id between 0 and 2147483647 then convert(int, res_file_id) end
              , @ppage = case when res_page_id between 0 and 2147483647 then convert(int, res_page_id) end
              , @pobj = null, @ppart = null
         from   #resource where id = @rid;
         select @pio   = case when isnull(p.task_wait_type, p.wait_type) like 'PAGEIOLATCH%' then 1 else 0 end
              , @pskip = case when isnull(p.task_wait_type, p.wait_type) like 'PAGEIOLATCH%' and @pageio_ms >= @PageIOLatchLookupBudgetMS then 1 else 0 end
         from   #session p where p.id = @rid;
         if @pskip = 1
            insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
            select 'p2', @dbid, 0, N'page lookup skipped: @PageIOLatchLookupBudgetMS = ' + convert(nvarchar(11), @PageIOLatchLookupBudgetMS) + N' ms spent', p.id, p.session_id, p.BLT, p.now
            from   #session p where p.id = @rid;
         else
         begin
            set @pt0 = sysdatetime();
            begin try
               if @HasPageInfo = 1
               begin
                  set @psql = N'select @pobj = object_id, @ppart = partition_id from sys.dm_db_page_info(@pdb, @pfile, @ppage, N''LIMITED'');';
                  exec sp_executesql @psql, N'@pdb int, @pfile int, @ppage int, @pobj bigint output, @ppart bigint output'
                                   , @pdb = @dbid, @pfile = @pfile, @ppage = @ppage, @pobj = @pobj output, @ppart = @ppart output;
                  update #session set isdbccpage = 2 where id = @rid;
               end
               else if @CanDbccPage = 1
               begin
                  truncate table #page;
                  set @psql = N'dbcc page (' + convert(nvarchar(20), @dbid) + N', ' + convert(nvarchar(20), @pfile) + N', ' + convert(nvarchar(20), @ppage) + N', 0) with tableresults, no_infomsgs;';
                  insert #page exec (@psql);
                  select @pobj  = convert(bigint, Value) from #page where Field like 'Metadata: ObjectId%'    and Value not like '%[^0-9-]%' and len(Value) between 1 and 19;
                  select @ppart = convert(bigint, Value) from #page where Field like 'Metadata: PartitionId%' and Value not like '%[^0-9-]%' and len(Value) between 1 and 19;
                  update #session set isdbccpage = 1 where id = @rid;
               end
               update #resource  set res_object_id = @pobj where id = @rid;
               update #session set resource_associated_entity_id = isnull(resource_associated_entity_id, @ppart) where id = @rid;
            end try
            begin catch
               insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
               select 'p1', @dbid, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now
               from   #session p
               where  p.id = @rid;
            end catch
            if @pio = 1 set @pageio_ms = @pageio_ms + datediff(millisecond, @pt0, sysdatetime());
         end
         select @rid = min(p.id) from #session p join #resource r on r.id = p.id
         where  p.id > @rid and p.resource_database_id = @dbid and r.res_file_id > 0 and r.res_page_id is not null and r.res_hobt_id is null and r.res_object_id is null;
      end

      /* Names from the database catalog, one statement per id kind, each in its own TRY/CATCH */
      set @sql = convert(nvarchar(max), N'') + N'
begin try
   update p
   set    wait_object_id = o.object_id, wait_schname = sc.name, wait_objname = o.name, wait_object_type = o.type
        , wait_index_id = pt.index_id, wait_indexname = ix.name, wait_partition_number = pt.partition_number
   from   #session p
   join   #resource  r  on r.id = p.id
   join   ' + @qdb + N'sys.partitions pt with (nolock) on pt.hobt_id = r.res_hobt_id
   join   ' + @qdb + N'sys.objects    o  with (nolock) on o.object_id = pt.object_id
   join   ' + @qdb + N'sys.schemas    sc with (nolock) on sc.schema_id = o.schema_id
   left join ' + @qdb + N'sys.indexes ix with (nolock) on ix.object_id = pt.object_id and ix.index_id = pt.index_id
   where  p.resource_database_id = @dbid and r.res_hobt_id is not null and p.wait_object_id is null;
end try
begin catch
   insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
   select ''h1'', @dbid, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now
   from   #session p
   join   #resource r on r.id = p.id
   where  p.resource_database_id = @dbid and r.res_hobt_id is not null and p.wait_object_id is null;
end catch
begin try
   update p
   set    wait_object_id = o.object_id, wait_schname = sc.name, wait_objname = o.name, wait_object_type = o.type
        , wait_index_id = pt.index_id, wait_indexname = ix.name, wait_partition_number = pt.partition_number
   from   #session p
   join   #resource  r  on r.id = p.id
   join   ' + @qdb + N'sys.allocation_units au with (nolock) on au.allocation_unit_id = r.res_au_id
   join   ' + @qdb + N'sys.partitions       pt with (nolock) on (au.type in (1, 3) and pt.hobt_id = au.container_id) or (au.type = 2 and pt.partition_id = au.container_id)
   join   ' + @qdb + N'sys.objects          o  with (nolock) on o.object_id = pt.object_id
   join   ' + @qdb + N'sys.schemas          sc with (nolock) on sc.schema_id = o.schema_id
   left join ' + @qdb + N'sys.indexes       ix with (nolock) on ix.object_id = pt.object_id and ix.index_id = pt.index_id
   where  p.resource_database_id = @dbid and r.res_au_id is not null and p.wait_object_id is null;
end try
begin catch
   insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
   select ''a1'', @dbid, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now
   from   #session p
   join   #resource r on r.id = p.id
   where  p.resource_database_id = @dbid and r.res_au_id is not null and p.wait_object_id is null;
end catch
begin try
   update p
   set    wait_object_id = o.object_id, wait_schname = sc.name, wait_objname = o.name, wait_object_type = o.type
        , wait_index_id = pt.index_id, wait_indexname = ix.name, wait_partition_number = pt.partition_number
   from   #session p
   join   #resource  r  on r.id = p.id
   join   ' + @qdb + N'sys.objects o  with (nolock) on o.object_id = r.res_object_id
   join   ' + @qdb + N'sys.schemas sc with (nolock) on sc.schema_id = o.schema_id
   left join ' + @qdb + N'sys.partitions pt with (nolock) on p.isdbccpage in (1, 2) and pt.object_id = o.object_id and pt.partition_id = p.resource_associated_entity_id
   left join ' + @qdb + N'sys.indexes    ix with (nolock) on ix.object_id = pt.object_id and ix.index_id = pt.index_id
   where  p.resource_database_id = @dbid and r.res_object_id is not null and p.wait_object_id is null;
end try
begin catch
   insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
   select ''o1'', @dbid, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now
   from   #session p
   join   #resource r on r.id = p.id
   where  p.resource_database_id = @dbid and r.res_object_id is not null and p.wait_object_id is null;
end catch
begin try
   update p
   set    wait_filename = f.name, wait_filepath = f.physical_name
   from   #session p
   join   ' + @qdb + N'sys.database_files f with (nolock) on f.file_id = p.wait_file_id
   where  p.resource_database_id = @dbid and p.resource_type = N''filelock'' and p.wait_file_id is not null;
end try
begin catch
   insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
   select ''f1'', @dbid, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now
   from   #session p
   where  p.resource_database_id = @dbid and p.resource_type = N''filelock'' and p.wait_file_id is not null;
end catch';
      begin try
         exec sp_executesql @sql, N'@dbid int', @dbid = @dbid;
      end try
      begin catch
         insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
         select 'n1', @dbid, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now
         from   #session p
         where  p.resource_database_id = @dbid;
      end catch
   end
   else
      insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
      select 's1', @dbid, 0, N'database ' + isnull(@dbname, N'(dropped)') + N' is not accessible (has_dbaccess = 0)', p.id, p.session_id, p.BLT, p.now
      from   #session p
      where  p.resource_database_id = @dbid;

   select @dbid = min(resource_database_id) from #session where resource_database_id > 0 and resource_database_id > @dbid;
end

/* Page resources that resolve to no object: tag the allocation page kind */
update p
set    wait_objname = case when r.res_page_id = 0 then N'file header'
                           when r.res_page_id = 1 or r.res_page_id % 8088 = 0 then N'PFS'
                           when r.res_page_id = 2 or r.res_page_id % 511232 = 0 then N'GAM'
                           when r.res_page_id = 3 or r.res_page_id % 511232 = 1 then N'SGAM'
                           when r.res_page_id = 6 or r.res_page_id % 511232 = 6 then N'DCM'
                           when r.res_page_id = 7 or r.res_page_id % 511232 = 7 then N'BCM'
                           when r.res_page_id = 9 and r.res_file_id = 1 then N'boot page' end
from   #session p
join   #resource r on r.id = p.id
where  r.res_page_id is not null and p.wait_object_id is null and p.wait_objname is null
  and (r.res_page_id % 8088 = 0 or r.res_page_id in (0, 1, 2, 3, 6, 7, 9) or r.res_page_id % 511232 in (0, 1, 6, 7));

set @t3 = sysdatetime(); set @tp0 = @t3; set @tp1 = @t3;   /* resolution done */

/* ===== SECTION: TEXT AND PLAN =====
   Nothing is kept between runs. Every run fetches the text of each distinct (sql_handle, offsets) key and
   the plan of each distinct (plan_handle, offsets) key among its rows, hashes them (chash = base64 of
   SHA-1, 28 characters, as the platform computes it) and writes sqltext_chash and qplan_chash on every
   row; the texts and the plans themselves are stored once per template hash by the OUTPUT section.
   Requires SQL Server 2016 or later (HASHBYTES over 8,000 bytes) and QUOTED_IDENTIFIER ON (base64 through
   the XML value() method; sqlcmd needs -I).
   sqltext_source: S = statement cut from the batch by the offsets; B = whole batch or module text by
   sql_handle (a session without a request, or a request without offsets with an ad hoc handle);
   I = sys.dm_exec_input_buffer (a request without offsets whose handle is not ad hoc, a row without a
   handle, or any row whose handle gave no text; a session without a request reads its last batch);
   N = no text. */

set nocount on;

if object_id('tempdb..#text_s') is not null drop table #text_s;
if object_id('tempdb..#text_i') is not null drop table #text_i;
if object_id('tempdb..#plan_p') is not null drop table #plan_p;
if object_id('tempdb..#text_new') is not null drop table #text_new;
if object_id('tempdb..#plan_new') is not null drop table #plan_new;

/* where the text of each row comes from */
update #session
set    sqltext_source = case when sql_handle is null or datalength(sql_handle) = 0                    then 'N'
                             when req_status is null                                                   then 'B'
                             when statement_start_offset is not null and statement_start_offset >= 0  then 'S'
                             when substring(sql_handle, 1, 1) = 0x02                                   then 'B'
                             else 'I' end;

/* ===== S and B: one sys.dm_exec_sql_text call per distinct key; the statement is cut from the batch by the offsets ===== */
create table #text_s (
   handle   varbinary(64)  not null primary key clustered    /* sql_handle + statement_start_offset + statement_end_offset */
 , shandle  varbinary(64)  not null
 , soff     integer        not null
 , eoff     integer        not null
 , text     nvarchar(max) collate database_default      null
 , chash    varchar(88) collate database_default        null
 , objid    integer            null                         /* module behind an object handle */
 , dbid     integer            null
);
create table #text_i (
   id         integer       not null primary key clustered   /* #session.id */
 , session_id integer       not null
 , request_id integer           null                         /* null = session without a request: its last batch */
 , text       nvarchar(max) collate database_default     null
 , chash      varchar(88) collate database_default       null
);
create table #plan_p (
   handle   varbinary(64) not null primary key clustered    /* plan_handle + statement_start_offset + statement_end_offset */
 , phandle  varbinary(64) not null
 , soff     integer       not null
 , eoff     integer       not null
 , qph      binary(8)         null                          /* the key's query_plan_hash */
 , store    bit           not null                          /* 1 = the plan is parsed and stored, 0 = it is fetched for its attributes alone */
 , plan_xml nvarchar(max) collate database_default     null
 , chash    varchar(88) collate database_default       null
);

/* HASHBYTES over more than 8,000 bytes needs SQL Server 2016; below it no text or plan is fetched (pass v1) */
declare @CanHash bit = case when @SQLMajorVersion >= 13 or @EngineEdition in (5, 8) then 1 else 0 end;
if @CanHash = 1
begin
insert #text_s (handle, shandle, soff, eoff)
select sql_handle + convert(binary(4), isnull(statement_start_offset, -1)) + convert(binary(4), isnull(statement_end_offset, -1))
     , sql_handle, isnull(statement_start_offset, -1), isnull(statement_end_offset, -1)
from   #session where sqltext_source in ('S', 'B')
group by sql_handle + convert(binary(4), isnull(statement_start_offset, -1)) + convert(binary(4), isnull(statement_end_offset, -1)), sql_handle, isnull(statement_start_offset, -1), isnull(statement_end_offset, -1);

update s
set    text  = case when s.soff < 0 then left(t.text, @MaxSleepingBatchChars)
                    when s.eoff < 0 then substring(t.text, s.soff / 2 + 1, 2147483647)
                    else substring(t.text, s.soff / 2 + 1, (s.eoff - s.soff) / 2 + 1) end
     , objid = t.objectid
     , dbid  = t.dbid
from   #text_s s
cross apply sys.dm_exec_sql_text(s.shandle) t;

update s
set    chash = cast('' as xml).value('xs:base64Binary(sql:column("x.hb"))', 'varchar(88)')
from   #text_s s
cross apply (select hb = hashbytes('SHA1', s.text)) x
where  s.text is not null;

/* ===== I: input buffer, one call per row, where the function exists (2014 SP2, 2016 SP1 and later) ===== */
insert #text_i (id, session_id, request_id)

select p.id, p.session_id, p.request_id
from   #session p
where  p.sqltext_source in ('I', 'N')
   or  (p.sqltext_source in ('S', 'B')
        and exists (select 1 from #text_s s
                    where  s.handle = p.sql_handle + convert(binary(4), isnull(p.statement_start_offset, -1)) + convert(binary(4), isnull(p.statement_end_offset, -1))
                      and  s.text is null));

if object_id('sys.dm_exec_input_buffer') is not null and exists (select 1 from #text_i)
begin try
   exec sp_executesql N'update c
                        set    text = left(ib.event_info, @max)
                        from   #text_i c
                        cross apply sys.dm_exec_input_buffer(c.session_id, c.request_id) ib
                        where  ib.event_info is not null;'
                    , N'@max int', @max = @MaxSleepingBatchChars;
end try
begin catch
   insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
   select 'i1', null, error_number(), error_message(), p.id, p.session_id, p.BLT, p.now
   from   #session p join #text_i c on c.id = p.id;
end catch

update c
set    chash = cast('' as xml).value('xs:base64Binary(sql:column("x.hb"))', 'varchar(88)')
from   #text_i c
cross apply (select hb = hashbytes('SHA1', c.text)) x
where  c.text is not null;

set @tp0 = sysdatetime();   /* text fetch done */

/* ===== P: one sys.dm_exec_text_query_plan call per distinct (plan_handle, offsets) key. A key is stored (its plan parsed, and the
   template kept) unless @QPlanSkipStorageOfKnownHashes = 1 and its query_plan_hash already has a template (ref_qplan_hash): the
   load trigger maps the rows of such a key to that template. With @QPlanLogAttributes = 1 every key is fetched, as the
   attributes of a plan are read from its text; with 0 only the keys to be stored are ===== */
insert #plan_p (handle, phandle, soff, eoff, qph, store)
select x.handle, x.plan_handle, x.statement_start_offset, x.statement_end_offset, max(x.query_plan_hash), max(x.store)
from  (select handle = plan_handle + convert(binary(4), statement_start_offset) + convert(binary(4), statement_end_offset)
            , plan_handle, statement_start_offset, statement_end_offset, query_plan_hash
            , store = case when @QPlanSkipStorageOfKnownHashes = 0 or not exists (select 1 from SqlBLT.ref_qplan_hash h where h.query_plan_hash = s.query_plan_hash) then 1 else 0 end
       from   #session s
       where  plan_handle is not null and statement_start_offset is not null and statement_end_offset is not null
         and  query_plan_hash is not null and query_plan_hash <> 0x0000000000000000) x
where  @QPlanLogAttributes = 1 or x.store = 1
group by x.handle, x.plan_handle, x.statement_start_offset, x.statement_end_offset;

if @QPlanSkipStorageOfKnownHashes = 1
   select @plans_skipped = count(distinct plan_handle + convert(binary(4), statement_start_offset) + convert(binary(4), statement_end_offset))
   from   #session s
   where  plan_handle is not null and statement_start_offset is not null and statement_end_offset is not null
     and  query_plan_hash is not null and query_plan_hash <> 0x0000000000000000
     and  exists (select 1 from SqlBLT.ref_qplan_hash h where h.query_plan_hash = s.query_plan_hash);

update p
set    plan_xml = tqp.query_plan
from   #plan_p p
cross apply sys.dm_exec_text_query_plan(p.phandle, p.soff, p.eoff) tqp;

/* the raw hash is the key under which a plan is stored: the plans that are not stored are not hashed */
update p
set    chash = cast('' as xml).value('xs:base64Binary(sql:column("x.hb"))', 'varchar(88)')
from   #plan_p p
cross apply (select hb = hashbytes('SHA1', p.plan_xml)) x
where  p.plan_xml is not null and p.store = 1;

select @plans_fetched = count(*) from #plan_p;
set @tp1 = sysdatetime();   /* plan fetch done */

/* ===== write-back: hashes on every row; text and plan on the first row of each hash in this run ===== */
update s
set    sqltext_chash   = x.chash
     , sqltext_objname = case when x.objid is not null and object_name(x.objid, x.dbid) is not null
                              then isnull(object_schema_name(x.objid, x.dbid) + N'.', N'') + object_name(x.objid, x.dbid) end
from   #session s
join   #text_s x on x.handle = s.sql_handle + convert(binary(4), isnull(s.statement_start_offset, -1)) + convert(binary(4), isnull(s.statement_end_offset, -1))
where  s.sqltext_source in ('S', 'B');

update s
set    sqltext_chash  = c.chash
     , sqltext_source = case when c.chash is not null then 'I' else s.sqltext_source end
from   #session s
join   #text_i c on c.id = s.id;

update s
set    qplan_chash = p.chash
from   #session s
join   #plan_p p on p.handle = s.plan_handle + convert(binary(4), s.statement_start_offset) + convert(binary(4), s.statement_end_offset)
where  p.chash is not null;

end
else
   insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
   values ('v1', null, 0, N'text and plan not fetched: SQL Server 2016 or later is required (HASHBYTES over 8,000 bytes)', null, 0, '', @now);

set @t4 = sysdatetime();   /* text and plan done */

/* ===== SECTION: OUTPUT (written into the SqlBLT tables of the current database) ===== */

declare @log_now datetime = convert(datetime, @now);

/* texts of this run: a raw hash without a row in ref_sqltext_key gets its row here. With @ParseSqlText = 1 the text is passed
   once through the SQL parser with the name options, and its template is stored once per template hash; with @ParseSqlText = 0
   the parser is not run and the text as captured takes the template's place, so that every distinct text is a row of its own.
   The template is stored with @ParseSqlText = 1, the original text that produced the row with @StoreSqlTextSample = 1; with
   neither, the row holds its hash alone. The key row maps the raw hash to the row. Rows carry the raw hash; the load trigger
   maps it through the key table. */
create table #text_new (chash varchar(88) collate database_default not null primary key, text nvarchar(max) collate database_default null, template nvarchar(max) collate database_default null, tchash varchar(88) collate database_default null);
insert #text_new (chash, text)
select u.chash, u.text
from   (select chash, text, rn = row_number() over (partition by chash order by (select null))
        from   (select chash, text from #text_s where chash is not null
                union all
                select chash, text from #text_i where chash is not null) x) u
where  u.rn = 1 and not exists (select 1 from SqlBLT.ref_sqltext_key k where k.sqltext_chash = u.chash);

/* the natively compiled parsers (_InMem) are used when they are installed, the interpreted ones (_Interp) otherwise */
declare @inmem bit = 0;
if object_id('SqlBLT.fnParseSQLJson_InMem', 'FN') is not null and object_id('SqlBLT.fnParseQPlan_InMem', 'FN') is not null set @inmem = 1;
set @u0 = sysdatetime();
if @ParseSqlText = 0 update #text_new set template = text;   /* not de-parameterised */
else if @inmem = 1 update #text_new set template = SqlBLT.fnParseSQLJson_InMem(replace(text, nchar(0), N' '), @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, 0, 1, N'?');   /* the Agent replaces NUL by a space */
else update #text_new set template = SqlBLT.fnParseSQLJson_Interp(replace(text, nchar(0), N' '), @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, 0, 1, N'?');
set @u1 = sysdatetime();   /* text templating done */
if @ParseSqlText = 1 select @texts_parsed = count(*), @text_chars = convert(int, isnull(sum(len(text)), 0)) from #text_new;

update n
set    tchash = cast('' as xml).value('xs:base64Binary(sql:column("x.hb"))', 'varchar(88)')
from   #text_new n
cross apply (select hb = hashbytes('SHA1', n.template)) x;

insert SqlBLT.ref_sqltext (sqltext_chash, sqltext_parsed, sqltextleading, sqltext_unparsed)
select n.tchash, case when @ParseSqlText = 1 then compress(n.template) end, case when @ParseSqlText = 1 or @StoreSqlTextSample = 1 then left(n.template, 2048) end, case when @StoreSqlTextSample = 1 then compress(n.text) end
from   (select tchash, template, text, rn = row_number() over (partition by tchash order by chash) from #text_new) n
where  n.rn = 1 and not exists (select 1 from SqlBLT.ref_sqltext t where t.sqltext_chash = n.tchash);

insert SqlBLT.ref_sqltext_key (sqltext_chash, sqltextid)
select n.chash, t.sqltextid
from   #text_new n join SqlBLT.ref_sqltext t on t.sqltext_chash = n.tchash;
set @u2 = sysdatetime();   /* text store done */

/* plans of this run: a raw hash without a row in ref_qplan_key gets its row here. With @ParseQPlans = 1 the plan is passed once
   through the plan parser with the name and @QPlan options, and its template is stored once per template hash; with
   @ParseQPlans = 0 the parser is not run and the plan as captured takes the template's place, so that every distinct plan
   fetched is a row of its own (section P: with @QPlanSkipStorageOfKnownHashes = 1 a plan is not stored when its query_plan_hash already
   has one). The template is stored with @ParseQPlans = 1, the raw plan that produced the row with @StoreQPlanSample = 1; with
   neither, the row holds its hash alone. The key row maps the raw hash to the row. Rows carry the raw hash; the load trigger
   maps it through the key table, and a row without one through its engine plan hash (ref_qplan_hash). */
create table #plan_new (chash varchar(88) collate database_default not null primary key, plan_xml nvarchar(max) collate database_default null, template nvarchar(max) collate database_default null, tchash varchar(88) collate database_default null, chars int null, ms int null);
insert #plan_new (chash, plan_xml, chars)
select u.chash, u.plan_xml, len(u.plan_xml)
from   (select chash, plan_xml, rn = row_number() over (partition by chash order by handle) from #plan_p where chash is not null) u
where  u.rn = 1 and not exists (select 1 from SqlBLT.ref_qplan_key k where k.qplan_chash = u.chash);

/* one plan at a time, timed: SqlBLT.log_capture carries the count, the characters, the total and the slowest */
set @u3 = sysdatetime();
declare @pc varchar(88), @pt datetime2;
if @ParseQPlans = 0 update #plan_new set template = plan_xml;   /* not de-parameterised: @pc stays null and the loop does not run */
else select @pc = min(chash) from #plan_new;
while @pc is not null
begin
   set @pt = sysdatetime();
   if @inmem = 1 update #plan_new set template = SqlBLT.fnParseQPlan_InMem(plan_xml, @QPlanStatementText, @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, @QPlanKeepMissingIndexes) where chash = @pc;
   else update #plan_new set template = SqlBLT.fnParseQPlan_Interp(plan_xml, @QPlanStatementText, @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, @QPlanKeepMissingIndexes) where chash = @pc;
   update #plan_new set ms = datediff(millisecond, @pt, sysdatetime()) where chash = @pc;
   select @pc = min(chash) from #plan_new where chash > @pc;
end
if @ParseQPlans = 1 select @plans_parsed = count(*), @plan_chars = isnull(sum(chars), 0), @plan_chars_max = isnull(max(chars), 0), @ms_plan_parse_max = isnull(max(ms), 0) from #plan_new;
set @u4 = sysdatetime();   /* plan templating done */

update n
set    tchash = cast('' as xml).value('xs:base64Binary(sql:column("x.hb"))', 'varchar(88)')
from   #plan_new n
cross apply (select hb = hashbytes('SHA1', n.template)) x;

insert SqlBLT.ref_qplan (qplan_chash, qplan_parsed, qplan_unparsed)
select n.tchash, case when @ParseQPlans = 1 then compress(n.template) end, case when @StoreQPlanSample = 1 then compress(n.plan_xml) end
from   (select tchash, template, plan_xml, rn = row_number() over (partition by tchash order by chash) from #plan_new) n
where  n.rn = 1 and not exists (select 1 from SqlBLT.ref_qplan q where q.qplan_chash = n.tchash);

insert SqlBLT.ref_qplan_key (qplan_chash, qplanid)
select n.chash, q.qplanid
from   #plan_new n join SqlBLT.ref_qplan q on q.qplan_chash = n.tchash;

/* engine plan hashes of the plans fetched in this run, each mapped once to the first template seen for it */
insert SqlBLT.ref_qplan_hash (query_plan_hash, qplanid)
select x.query_plan_hash, min(k.qplanid)
from   (select distinct s.query_plan_hash, p.chash
        from   #session s
        join   #plan_p p on p.handle = s.plan_handle + convert(binary(4), s.statement_start_offset) + convert(binary(4), s.statement_end_offset)
        where  p.chash is not null and s.query_plan_hash is not null and s.query_plan_hash <> 0x0000000000000000) x
join   SqlBLT.ref_qplan_key k on k.qplan_chash = x.chash
where  not exists (select 1 from SqlBLT.ref_qplan_hash h where h.query_plan_hash = x.query_plan_hash)
group by x.query_plan_hash;
set @u5 = sysdatetime();   /* plan store done */

/* ===== the missing index recommendations of SQL Server for the queries of this run (@CaptureMissingIndexes = 1). A query is a row's
   query_hash and query_plan_hash; a row without them (a sleeping session) or without a text has none. Where the instance has
   sys.dm_db_missing_index_group_stats_query (SQL Server 2019 and later) the view is read once, for the queries of the run:
   a row of it is a recommendation, with its figures and its group_handle. The index of a recommendation is in
   sys.dm_db_missing_index_details, which costs several times as much to read: it is read only for a recommendation that is
   not stored yet with that group_handle (a handle stays what it is while the instance runs, so a row seen since the instance
   started is found again by it). The row of a recommendation found again takes the run as its last_seen and the figures of
   the view, once a minute. Where the instance has not the view, the MissingIndexes element is read from each plan fetched in
   this run, as fetched; a plan that is not fetched (@QPlanLogAttributes = 0 with @QPlanSkipStorageOfKnownHashes = 1 and a known query_plan_hash) gives none, and
   the rows already stored for a query of the run take the run as their last_seen, once a minute. An index is stored once
   (SqlBLT.ref_missing_index), and once per statement text and query it is recommended for (SqlBLT.ref_query_missing_index).
   A failure is logged (pass m1) and loses nothing else of the run. ===== */
declare @missing_indexes int = null, @mi_view bit = case when object_id(N'sys.dm_db_missing_index_group_stats_query') is not null then 1 else 0 end;
if @CaptureMissingIndexes = 1
begin
   set @missing_indexes = 0;
   begin try
      /* the queries of the run, each with its statement text */
      create table #mi_q (sqltextid int not null, query_hash binary(8) not null, query_plan_hash binary(8) not null, primary key clustered (sqltextid, query_hash, query_plan_hash));
      insert #mi_q (sqltextid, query_hash, query_plan_hash)
      select distinct k.sqltextid, s.query_hash, s.query_plan_hash
      from   #session s
      join   SqlBLT.ref_sqltext_key k on k.sqltext_chash = s.sqltext_chash
      where  s.query_hash is not null and s.query_hash <> 0x0000000000000000 and s.query_plan_hash is not null and s.query_plan_hash <> 0x0000000000000000
      option (keepfixed plan);
      if @@rowcount > 0
      begin
         /* a recommendation: the table's three-part name and the three column lists, as the view gives them */
         create table #mi (
             sqltextid int not null, query_hash binary(8) not null, query_plan_hash binary(8) not null
           , stmt nvarchar(4000) collate database_default null, eq nvarchar(4000) collate database_default null, ineq nvarchar(4000) collate database_default null, incl nvarchar(4000) collate database_default null
           , impact float null, seeks bigint null, scans bigint null, cost float null, grp int null
           , hash as convert(binary(16), hashbytes('MD5', convert(nvarchar(max), isnull(stmt, N'')) + N'|' + isnull(eq, N'') + N'|' + isnull(ineq, N'') + N'|' + isnull(incl, N''))));
         if @mi_view = 1
         begin
            declare @mi_start datetime = (select sqlserver_start_time from sys.dm_os_sys_info);
            create table #mi_s (sqltextid int not null, query_hash binary(8) not null, query_plan_hash binary(8) not null, group_handle int not null, impact float null, seeks bigint null, scans bigint null, cost float null, known bit not null);
            insert #mi_s (sqltextid, query_hash, query_plan_hash, group_handle, impact, seeks, scans, cost, known)
            select k.sqltextid, k.query_hash, k.query_plan_hash, q.group_handle, max(q.avg_user_impact), sum(q.user_seeks), sum(q.user_scans), max(q.avg_total_user_cost), 0
            from   #mi_q k
            join   sys.dm_db_missing_index_group_stats_query q on q.query_hash = k.query_hash and q.query_plan_hash = k.query_plan_hash
            group by k.sqltextid, k.query_hash, k.query_plan_hash, q.group_handle
            option (keepfixed plan);
            if @@rowcount > 0
            begin
               set @missing_indexes = (select count(*) from #mi_s);
               /* the recommendations stored with their handle since the instance started: found again */
               update s
               set    s.known = 1
               from   #mi_s s
               where  exists (select 1 from SqlBLT.ref_query_missing_index l
                              where l.sqltextid = s.sqltextid and l.query_hash = s.query_hash and l.query_plan_hash = s.query_plan_hash and l.group_handle = s.group_handle and l.last_seen >= @mi_start)
               option (keepfixed plan);
               update l
               set    l.last_seen = @log_now, l.avg_user_impact = s.impact, l.user_seeks = s.seeks, l.user_scans = s.scans, l.avg_total_user_cost = s.cost
               from   #mi_s s
               join   SqlBLT.ref_query_missing_index l on l.sqltextid = s.sqltextid and l.query_hash = s.query_hash and l.query_plan_hash = s.query_plan_hash and l.group_handle = s.group_handle
               where  s.known = 1 and l.last_seen >= @mi_start and l.last_seen <= dateadd(second, -60, @log_now)
               option (keepfixed plan);
               /* the others: their index, from sys.dm_db_missing_index_details */
               if exists (select 1 from #mi_s where known = 0)
                  insert #mi (sqltextid, query_hash, query_plan_hash, stmt, eq, ineq, incl, impact, seeks, scans, cost, grp)
                  select s.sqltextid, s.query_hash, s.query_plan_hash, d.statement, d.equality_columns, d.inequality_columns, d.included_columns
                       , max(s.impact), sum(s.seeks), sum(s.scans), max(s.cost), max(s.group_handle)
                  from   #mi_s s
                  join   sys.dm_db_missing_index_groups g on g.index_group_handle = s.group_handle
                  join   sys.dm_db_missing_index_details d on d.index_handle = g.index_handle
                  where  s.known = 0
                  group by s.sqltextid, s.query_hash, s.query_plan_hash, d.statement, d.equality_columns, d.inequality_columns, d.included_columns
                  option (keepfixed plan);
            end
         end
         else if exists (select 1 from #plan_p where plan_xml is not null)
         begin
            /* the MissingIndexes element of each plan fetched, cut out of the plan's text and read as XML: a MissingIndexGroup has its
               Impact and one MissingIndex with the table and its ColumnGroup elements (EQUALITY, INEQUALITY, INCLUDE) */
            create table #mi_x (handle varbinary(64) not null primary key clustered, x xml null);
            insert #mi_x (handle, x)
            select p.handle, try_convert(xml, substring(p.plan_xml, a.i, b.j - a.i + 17))
            from   #plan_p p
            cross apply (select i = charindex(N'<MissingIndexes>' collate Latin1_General_BIN2, p.plan_xml collate Latin1_General_BIN2)) a
            cross apply (select j = case when a.i > 0 then charindex(N'</MissingIndexes>' collate Latin1_General_BIN2, p.plan_xml collate Latin1_General_BIN2, a.i) else 0 end) b
            where  p.plan_xml is not null and a.i > 0 and b.j > a.i;
            if @@rowcount > 0
               insert #mi (sqltextid, query_hash, query_plan_hash, stmt, eq, ineq, incl, impact)
               select q.sqltextid, q.query_hash, q.query_plan_hash, y.stmt, y.eq, y.ineq, y.incl, max(y.impact)
               from   (select x.handle, impact = g.n.value('@Impact', 'float')
                            , stmt = left(i.n.value('@Database', 'nvarchar(260)') + N'.' + i.n.value('@Schema', 'nvarchar(260)') + N'.' + i.n.value('@Table', 'nvarchar(260)'), 4000)
                            , eq = nullif(left(replace(i.n.query('data(ColumnGroup[@Usage="EQUALITY"]/Column/@Name)').value('.', 'nvarchar(max)'), N'] [', N'], ['), 4000), N'')
                            , ineq = nullif(left(replace(i.n.query('data(ColumnGroup[@Usage="INEQUALITY"]/Column/@Name)').value('.', 'nvarchar(max)'), N'] [', N'], ['), 4000), N'')
                            , incl = nullif(left(replace(i.n.query('data(ColumnGroup[@Usage="INCLUDE"]/Column/@Name)').value('.', 'nvarchar(max)'), N'] [', N'], ['), 4000), N'')
                       from   #mi_x x
                       cross apply x.x.nodes('/MissingIndexes/MissingIndexGroup') g (n)
                       cross apply g.n.nodes('MissingIndex') i (n)) y
               join   (select distinct handle = s.plan_handle + convert(binary(4), s.statement_start_offset) + convert(binary(4), s.statement_end_offset), k.sqltextid, s.query_hash, s.query_plan_hash
                       from   #session s
                       join   SqlBLT.ref_sqltext_key k on k.sqltext_chash = s.sqltext_chash
                       where  s.plan_handle is not null and s.statement_start_offset is not null and s.statement_end_offset is not null
                         and  s.query_hash is not null and s.query_hash <> 0x0000000000000000 and s.query_plan_hash is not null and s.query_plan_hash <> 0x0000000000000000) q on q.handle = y.handle
               where  y.stmt is not null
               group by q.sqltextid, q.query_hash, q.query_plan_hash, y.stmt, y.eq, y.ineq, y.incl
               option (keepfixed plan);
         end
         if exists (select 1 from #mi)
         begin
            insert SqlBLT.ref_missing_index (missing_index_hash, dbname, schname, objname, equality_columns, inequality_columns, included_columns)
            select x.hash, parsename(x.stmt, 3), parsename(x.stmt, 2), isnull(parsename(x.stmt, 1), left(x.stmt, 128)), x.eq, x.ineq, x.incl
            from   (select hash, stmt, eq, ineq, incl, rn = row_number() over (partition by hash order by (select null)) from #mi) x
            where  x.rn = 1 and not exists (select 1 from SqlBLT.ref_missing_index m where m.missing_index_hash = x.hash)
            option (keepfixed plan);
            update l
            set    l.last_seen = @log_now, l.avg_user_impact = x.impact, l.user_seeks = x.seeks, l.user_scans = x.scans, l.avg_total_user_cost = x.cost, l.group_handle = x.grp
            from   #mi x
            join   SqlBLT.ref_missing_index m on m.missing_index_hash = x.hash
            join   SqlBLT.ref_query_missing_index l on l.sqltextid = x.sqltextid and l.query_hash = x.query_hash and l.query_plan_hash = x.query_plan_hash and l.missing_index_id = m.missing_index_id
            option (keepfixed plan);
            insert SqlBLT.ref_query_missing_index (sqltextid, query_hash, query_plan_hash, missing_index_id, first_seen, last_seen, avg_user_impact, user_seeks, user_scans, avg_total_user_cost, group_handle)
            select x.sqltextid, x.query_hash, x.query_plan_hash, m.missing_index_id, @log_now, @log_now, x.impact, x.seeks, x.scans, x.cost, x.grp
            from   #mi x
            join   SqlBLT.ref_missing_index m on m.missing_index_hash = x.hash
            where  not exists (select 1 from SqlBLT.ref_query_missing_index l where l.sqltextid = x.sqltextid and l.query_hash = x.query_hash and l.query_plan_hash = x.query_plan_hash and l.missing_index_id = m.missing_index_id)
            option (keepfixed plan);
         end
         /* without the view: the recommendations stored for the queries of the run take this run as their last_seen, once a minute */
         if @mi_view = 0
         begin
            update l
            set    l.last_seen = @log_now
            from   #mi_q q
            join   SqlBLT.ref_query_missing_index l on l.sqltextid = q.sqltextid and l.query_hash = q.query_hash and l.query_plan_hash = q.query_plan_hash
            where  l.last_seen <= dateadd(second, -60, @log_now)
            option (keepfixed plan);
            select @missing_indexes = count(*)
            from   #mi_q q
            join   SqlBLT.ref_query_missing_index l on l.sqltextid = q.sqltextid and l.query_hash = q.query_hash and l.query_plan_hash = q.query_plan_hash
            option (keepfixed plan);
         end
      end
   end try
   begin catch
      insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
      values ('m1', null, error_number(), left(error_message(), 2048), null, 0, '', @now);
   end catch
end
set @u6 = sysdatetime();   /* missing index recommendations done */

/* ===== the attributes of the query plans of this run (@QPlanLogAttributes = 1), read from the text of each plan fetched. The values
   that differ from one compilation of a plan to the next (CompileTime, CompileCPU, CompileMemory, the SerialDesiredMemory of the
   memory grant) are a row of SqlBLT.ref_qplan_time. The others are a row of SqlBLT.ref_qplan_attribute per plan and combination:
   UsePlan, the plan guide, NonParallelPlanReason, CardinalityEstimationModelVersion, StatementOptmEarlyAbortReason, the number
   of joins without a join predicate (NoJoinPredicate) and three lists: the columns without statistics (ColumnsWithNoStatistics),
   the conversions that affect the plan (PlanAffectingConvert) and the filtered indexes that the statement cannot use
   (UnmatchedIndexes). The lists are cut out of the plan's text as its Warnings and UnmatchedIndexes elements and read as XML.
   A column, a conversion and an index are each stored once and listed per combination; a combination is found again by
   att_hash, the hash of its values and of the ids of its lists. The rows of the run take the two ids (qplan_att_id,
   qplan_time_id), and SqlBLT.ref_query_qplan_attribute the statement texts of the run with their combinations; a last_seen is
   written at most once a minute. The names are stored as SQL Server gives them; the literals of a conversion's expression are
   masked by the SQL parser. A failure is logged (pass a1) and loses nothing else of the run. ===== */
if @QPlanLogAttributes = 1 and exists (select 1 from #plan_p where plan_xml is not null)
begin
   declare @qa_tran bit = case when @@trancount = 0 then 1 else 0 end;
   begin try
      create table #pa (
          handle varbinary(64) not null primary key clustered, qplanid int not null
        , compile_ms int null, compile_cpu_ms int null, compile_memory_kb int null, serial_desired_memory_kb bigint null
        , use_plan bit null, plan_guide_db nvarchar(128) collate database_default null, plan_guide_name nvarchar(128) collate database_default null
        , non_parallel_plan_reason varchar(80) collate database_default null, ce_model_version smallint null, optm_early_abort_reason varchar(30) collate database_default null
        , no_join_predicates smallint not null default 0, has_lists bit not null, njp bigint not null, head nvarchar(max) collate database_default null
        , w xml null, att_hash binary(16) null, qplan_att_id int null, qplan_time_id int null
        , plan_guide_db_id int null, plan_guide_name_id int null, non_parallel_plan_reason_id int null, optm_early_abort_reason_id int null);
      create table #pa_col (handle varbinary(64) not null, dbname nvarchar(128) collate database_default null, schname nvarchar(128) collate database_default null, objname nvarchar(128) collate database_default null
                          , colname nvarchar(128) collate database_default not null, qplan_column_id int null, dbname_id int null, schname_id int null, objname_id int null);
      create table #pa_cv (handle varbinary(64) not null, issue varchar(20) collate database_default not null, expr nvarchar(max) collate database_default not null, to_type nvarchar(60) collate database_default null
                         , dbname nvarchar(128) collate database_default null, schname nvarchar(128) collate database_default null, objname nvarchar(128) collate database_default null, colname nvarchar(128) collate database_default null
                         , expression nvarchar(400) collate database_default null, qplan_column_id int null, qplan_convert_id int null
                         , ai bigint null, seg nvarchar(700) collate database_default null, dbname_id int null, schname_id int null, objname_id int null, issue_id int null, to_type_id int null);
      create table #pa_ix (handle varbinary(64) not null, dbname nvarchar(128) collate database_default null, schname nvarchar(128) collate database_default null, objname nvarchar(128) collate database_default null
                         , indexname nvarchar(128) collate database_default not null, qplan_index_id int null, dbname_id int null, schname_id int null, objname_id int null);
      create table #pa_new (qplan_att_id int not null primary key, qplanid int not null, att_hash binary(16) not null);
      create table #pa_q (sqltextid int not null, qplan_att_id int not null, primary key clustered (sqltextid, qplan_att_id));

      /* each plan fetched is read as few times as its length allows. Its single values stand in the start tags of the statement, of
         the plan and of the memory grant, all before the first operator: that head of the text is kept, and the values are read
         from it, each the text between the quotes that follow its name. The whole text is searched twice more: for a Warnings
         element and for a NoJoinPredicate, either of which an operator anywhere in the plan may carry */
      insert #pa (handle, qplanid, head, has_lists, njp)
      select p.handle, q.qplanid, case when r.rel > 0 then left(p.plan_xml, r.rel - 1) else p.plan_xml end
           , case when charindex(N'<Warnings', b.t) > 0 then 1 else 0 end, charindex(N'NoJoinPredicate="', b.t)
      from   #plan_p p
      cross apply (select qplanid = coalesce((select k.qplanid from SqlBLT.ref_qplan_key k where k.qplan_chash = p.chash), (select h.qplanid from SqlBLT.ref_qplan_hash h where h.query_plan_hash = p.qph))) q
      cross apply (select t = p.plan_xml collate Latin1_General_BIN2) b
      cross apply (select rel = charindex(N'<RelOp ', b.t)) r
      where  p.plan_xml is not null and q.qplanid is not null
      option (keepfixed plan);
      update p
      set    p.compile_ms = try_convert(int, v.ct), p.compile_cpu_ms = try_convert(int, v.cc), p.compile_memory_kb = try_convert(int, v.cm), p.serial_desired_memory_kb = try_convert(bigint, v.sd)
           , p.use_plan = case when v.up in (N'true', N'1') then 1 when v.up in (N'false', N'0') then 0 end
           , p.plan_guide_db = left(replace(replace(replace(replace(replace(v.gd, N'&lt;', N'<'), N'&gt;', N'>'), N'&quot;', N'"'), N'&apos;', N''''), N'&amp;', N'&'), 128), p.plan_guide_name = left(replace(replace(replace(replace(replace(v.gn, N'&lt;', N'<'), N'&gt;', N'>'), N'&quot;', N'"'), N'&apos;', N''''), N'&amp;', N'&'), 128)
           , p.non_parallel_plan_reason = left(v.np, 80), p.ce_model_version = try_convert(smallint, v.ce), p.optm_early_abort_reason = left(v.ea, 30)
           , p.has_lists = case when p.has_lists = 1 or charindex(N'<UnmatchedIndexes>', b.t) > 0 then 1 else 0 end
      from   #pa p
      cross apply (select t = p.head collate Latin1_General_BIN2) b
      cross apply (select ct = charindex(N' CompileTime="', b.t), cc = charindex(N' CompileCPU="', b.t), cm = charindex(N' CompileMemory="', b.t), sd = charindex(N' SerialDesiredMemory="', b.t), up = charindex(N' UsePlan="', b.t), gd = charindex(N' PlanGuideDB="', b.t), gn = charindex(N' PlanGuideName="', b.t), np = charindex(N' NonParallelPlanReason="', b.t), ce = charindex(N' CardinalityEstimationModelVersion="', b.t), ea = charindex(N' StatementOptmEarlyAbortReason="', b.t)) i
      cross apply (select ct = case when i.ct > 0 then substring(p.head, i.ct + 14, charindex(N'"', b.t, i.ct + 14) - i.ct - 14) end
                        , cc = case when i.cc > 0 then substring(p.head, i.cc + 13, charindex(N'"', b.t, i.cc + 13) - i.cc - 13) end
                        , cm = case when i.cm > 0 then substring(p.head, i.cm + 16, charindex(N'"', b.t, i.cm + 16) - i.cm - 16) end
                        , sd = case when i.sd > 0 then substring(p.head, i.sd + 22, charindex(N'"', b.t, i.sd + 22) - i.sd - 22) end
                        , up = case when i.up > 0 then substring(p.head, i.up + 10, charindex(N'"', b.t, i.up + 10) - i.up - 10) end
                        , gd = case when i.gd > 0 then substring(p.head, i.gd + 14, charindex(N'"', b.t, i.gd + 14) - i.gd - 14) end
                        , gn = case when i.gn > 0 then substring(p.head, i.gn + 16, charindex(N'"', b.t, i.gn + 16) - i.gn - 16) end
                        , np = case when i.np > 0 then substring(p.head, i.np + 24, charindex(N'"', b.t, i.np + 24) - i.np - 24) end
                        , ce = case when i.ce > 0 then substring(p.head, i.ce + 36, charindex(N'"', b.t, i.ce + 36) - i.ce - 36) end
                        , ea = case when i.ea > 0 then substring(p.head, i.ea + 32, charindex(N'"', b.t, i.ea + 32) - i.ea - 32) end) v
      option (keepfixed plan);
      update a
      set    a.no_join_predicates = convert(smallint, case when n.n > 32767 then 32767 else n.n end)
      from   #pa a
      join   #plan_p p on p.handle = a.handle
      cross apply (select t = p.plan_xml collate Latin1_General_BIN2) b
      cross apply (select n = (len(b.t) - len(replace(b.t, N'NoJoinPredicate="1"', N''))) / 19 + (len(b.t) - len(replace(b.t, N'NoJoinPredicate="true"', N''))) / 22) n
      where  a.njp > 0
      option (keepfixed plan);

      /* the lists: the Warnings elements and the UnmatchedIndexes element of a plan that has any, cut out of its text */
      if exists (select 1 from #pa where has_lists = 1)
      begin
         declare @qa_h varbinary(64), @qa_t nvarchar(max), @qa_f nvarchar(max), @qa_i bigint, @qa_j bigint, @qa_e bigint;
         select @qa_h = min(handle) from #pa where has_lists = 1 option (keepfixed plan);
         while @qa_h is not null
         begin
            select @qa_t = plan_xml, @qa_f = N'', @qa_i = 1 from #plan_p where handle = @qa_h option (keepfixed plan);
            while 1 = 1
            begin
               set @qa_i = charindex(N'<Warnings' collate Latin1_General_BIN2, @qa_t collate Latin1_General_BIN2, @qa_i);
               if @qa_i = 0 break;
               set @qa_e = charindex(N'>' collate Latin1_General_BIN2, @qa_t collate Latin1_General_BIN2, @qa_i);
               if @qa_e = 0 break;
               if substring(@qa_t, @qa_e - 1, 1) = N'/' set @qa_j = @qa_e;                                    /* an element without content */
               else
               begin
                  set @qa_j = charindex(N'</Warnings>' collate Latin1_General_BIN2, @qa_t collate Latin1_General_BIN2, @qa_e);
                  if @qa_j = 0 break;
                  set @qa_j += 10;
               end
               set @qa_f += substring(@qa_t, @qa_i, @qa_j - @qa_i + 1);
               set @qa_i = @qa_j + 1;
            end
            set @qa_i = charindex(N'<UnmatchedIndexes>' collate Latin1_General_BIN2, @qa_t collate Latin1_General_BIN2);
            if @qa_i > 0
            begin
               set @qa_j = charindex(N'</UnmatchedIndexes>' collate Latin1_General_BIN2, @qa_t collate Latin1_General_BIN2, @qa_i);
               if @qa_j > 0 set @qa_f += substring(@qa_t, @qa_i, @qa_j - @qa_i + 19);
            end
            update #pa set w = try_convert(xml, N'<r>' + @qa_f + N'</r>') where handle = @qa_h option (keepfixed plan);
            select @qa_h = min(handle) from #pa where has_lists = 1 and handle > @qa_h option (keepfixed plan);
         end
         /* the columns without statistics */
         insert #pa_col (handle, dbname, schname, objname, colname)
         select distinct a.handle, u.d, u.s, u.o, u.c
         from   #pa a
         cross apply a.w.nodes('/r/Warnings/ColumnsWithNoStatistics/ColumnReference') c (n)
         cross apply (select d = c.n.value('@Database', 'nvarchar(260)'), s = c.n.value('@Schema', 'nvarchar(260)'), o = c.n.value('@Table', 'nvarchar(260)'), c = c.n.value('@Column', 'nvarchar(260)')) r
         cross apply (select d = left(case when len(r.d) > 2 and left(r.d, 1) = N'[' and right(r.d, 1) = N']' then replace(substring(r.d, 2, len(r.d) - 2), N']]', N']') else r.d end, 128), s = left(case when len(r.s) > 2 and left(r.s, 1) = N'[' and right(r.s, 1) = N']' then replace(substring(r.s, 2, len(r.s) - 2), N']]', N']') else r.s end, 128), o = left(case when len(r.o) > 2 and left(r.o, 1) = N'[' and right(r.o, 1) = N']' then replace(substring(r.o, 2, len(r.o) - 2), N']]', N']') else r.o end, 128), c = left(case when len(r.c) > 2 and left(r.c, 1) = N'[' and right(r.c, 1) = N']' then replace(substring(r.c, 2, len(r.c) - 2), N']]', N']') else r.c end, 128)) u
         where  a.w is not null and u.c is not null option (keepfixed plan);
         /* the conversions: the issue and the expression; of the expression the data type converted to, and the column converted where
            its first argument is one (CONVERT_IMPLICIT(type,[database].[schema].[table].[column],style)) */
         insert #pa_cv (handle, issue, expr)
         select distinct a.handle, r.i, r.e
         from   #pa a
         cross apply a.w.nodes('/r/Warnings/PlanAffectingConvert') c (n)
         cross apply (select i = left(c.n.value('@ConvertIssue', 'varchar(60)'), 20), e = c.n.value('@Expression', 'nvarchar(max)')) r
         where  a.w is not null and r.i is not null and r.e is not null option (keepfixed plan);
         update v
         set    v.to_type = left(ltrim(rtrim(t.ty)), 60), v.dbname = n.d, v.schname = n.s, v.objname = n.o, v.colname = n.c
         from   #pa_cv v
         cross apply (select e = v.expr collate Latin1_General_BIN2) b
         cross apply (select p1 = case when b.e like N'CONVERT[_]IMPLICIT(%' then 17 when b.e like N'CONVERT(%' then 8 else 0 end) s
         cross apply (select c1 = case when s.p1 > 0 then charindex(N',', b.e, s.p1) else 0 end, o1 = case when s.p1 > 0 then charindex(N'(', b.e, s.p1 + 1) else 0 end) f
         cross apply (select sep = case when f.c1 = 0 then 0 when f.o1 > 0 and f.o1 < f.c1 then charindex(N',', b.e, charindex(N')', b.e, f.o1)) else f.c1 end) g
         cross apply (select ty = case when g.sep > s.p1 + 1 then substring(v.expr, s.p1 + 1, g.sep - s.p1 - 1) end
                           , arg = case when g.sep > 0 and substring(v.expr, g.sep + 1, 1) = N'[' then substring(v.expr, g.sep + 1, 600) end) t
         cross apply (select a2 = case when t.arg is not null then left(t.arg, isnull(nullif(charindex(N',', t.arg), 0), 601) - 1) end) h
         cross apply (select a3 = case when charindex(N' as ', h.a2) > 0 then left(h.a2, charindex(N' as ', h.a2) - 1) else h.a2 end) k
         cross apply (select d = parsename(k.a3, 4), s = parsename(k.a3, 3), o = parsename(k.a3, 2), c = case when parsename(k.a3, 2) is not null then parsename(k.a3, 1) end) n option (keepfixed plan);
         /* an expression that names its column by the alias of its table ([alias].[column]): the table of that alias and column, from
            the ColumnReference element of the plan that carries both (its Database, Schema and Table precede its Alias) */
         update v
         set    v.ai = charindex((N' Alias="[' + replace(v.objname, N']', N']]') + N']" Column="' + v.colname + N'"') collate Latin1_General_BIN2, p.plan_xml collate Latin1_General_BIN2)
         from   #pa_cv v
         join   #plan_p p on p.handle = v.handle
         where  v.colname is not null and v.objname is not null and v.dbname is null and v.schname is null option (keepfixed plan);
         update v
         set    v.seg = substring(p.plan_xml, case when v.ai > 700 then v.ai - 700 else 1 end, case when v.ai > 700 then 700 else v.ai - 1 end)
         from   #pa_cv v
         join   #plan_p p on p.handle = v.handle
         where  v.ai > 1 option (keepfixed plan);
         update v
         set    v.dbname = u.d, v.schname = u.s, v.objname = u.o
         from   #pa_cv v
         cross apply (select seg = v.seg) g
         cross apply (select r = charindex(N' ecnerefeRnmuloC<' collate Latin1_General_BIN2, reverse(g.seg) collate Latin1_General_BIN2)) h
         cross apply (select tail = case when h.r > 0 then substring(g.seg, len(g.seg) - h.r - 15, 700) end) k
         cross apply (select pd = charindex(N' Database="', k.tail), ps = charindex(N' Schema="', k.tail), pt = charindex(N' Table="', k.tail)) q
         cross apply (select d = case when q.pd > 0 then substring(k.tail, q.pd + 11, charindex(N'"', k.tail, q.pd + 11) - q.pd - 11) end
                           , s = case when q.ps > 0 then substring(k.tail, q.ps + 9, charindex(N'"', k.tail, q.ps + 9) - q.ps - 9) end
                           , o = case when q.pt > 0 then substring(k.tail, q.pt + 8, charindex(N'"', k.tail, q.pt + 8) - q.pt - 8) end) r
         cross apply (select d = left(case when len(r.d) > 2 and left(r.d, 1) = N'[' and right(r.d, 1) = N']' then replace(substring(r.d, 2, len(r.d) - 2), N']]', N']') else r.d end, 128), s = left(case when len(r.s) > 2 and left(r.s, 1) = N'[' and right(r.s, 1) = N']' then replace(substring(r.s, 2, len(r.s) - 2), N']]', N']') else r.s end, 128), o = left(case when len(r.o) > 2 and left(r.o, 1) = N'[' and right(r.o, 1) = N']' then replace(substring(r.o, 2, len(r.o) - 2), N']]', N']') else r.o end, 128)) u
         where  v.seg is not null and u.o is not null option (keepfixed plan);
         if @inmem = 1 update #pa_cv set expression = left(SqlBLT.fnParseSQLJson_InMem(expr, @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, 0, 1, N'?'), 400) option (keepfixed plan);
         else update #pa_cv set expression = left(SqlBLT.fnParseSQLJson_Interp(expr, @KeepDatabaseNames, @KeepSchemaNames, @KeepObjectNames, 0, 1, N'?'), 400) option (keepfixed plan);
         update #pa_cv set expression = N'' where expression is null option (keepfixed plan);
         /* the filtered indexes that the statement cannot use */
         insert #pa_ix (handle, dbname, schname, objname, indexname)
         select distinct a.handle, u.d, u.s, u.o, u.i
         from   #pa a
         cross apply a.w.nodes('/r/UnmatchedIndexes/Parameterization/Object') c (n)
         cross apply (select d = c.n.value('@Database', 'nvarchar(260)'), s = c.n.value('@Schema', 'nvarchar(260)'), o = c.n.value('@Table', 'nvarchar(260)'), i = c.n.value('@Index', 'nvarchar(260)')) r
         cross apply (select d = left(case when len(r.d) > 2 and left(r.d, 1) = N'[' and right(r.d, 1) = N']' then replace(substring(r.d, 2, len(r.d) - 2), N']]', N']') else r.d end, 128), s = left(case when len(r.s) > 2 and left(r.s, 1) = N'[' and right(r.s, 1) = N']' then replace(substring(r.s, 2, len(r.s) - 2), N']]', N']') else r.s end, 128), o = left(case when len(r.o) > 2 and left(r.o, 1) = N'[' and right(r.o, 1) = N']' then replace(substring(r.o, 2, len(r.o) - 2), N']]', N']') else r.o end, 128), i = left(case when len(r.i) > 2 and left(r.i, 1) = N'[' and right(r.i, 1) = N']' then replace(substring(r.i, 2, len(r.i) - 2), N']]', N']') else r.i end, 128)) u
         where  a.w is not null and u.i is not null option (keepfixed plan);

         /* each text value, column, conversion and index is stored once; a value and the rows that name it in one transaction, so
            that SqlBLT.MaintainPartitions, which deletes the values no row names, never meets a value before its rows */
         if @qa_tran = 1 and @@trancount = 0 begin transaction;
         insert SqlBLT.ref_qplan_value (qplan_value)
         select x.v
         from  (select v = dbname from #pa_col union select schname from #pa_col union select objname from #pa_col
                union select dbname from #pa_cv union select schname from #pa_cv union select objname from #pa_cv
                union select convert(nvarchar(128), issue) from #pa_cv union select convert(nvarchar(128), to_type) from #pa_cv
                union select dbname from #pa_ix union select schname from #pa_ix union select objname from #pa_ix) x
         where  x.v is not null and not exists (select 1 from SqlBLT.ref_qplan_value r where r.qplan_value = x.v) option (keepfixed plan);
         update x set x.dbname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.dbname), x.schname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.schname), x.objname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.objname) from #pa_col x option (keepfixed plan);
         update x set x.dbname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.dbname), x.schname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.schname), x.objname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.objname), x.issue_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = convert(nvarchar(128), x.issue)), x.to_type_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = convert(nvarchar(128), x.to_type)) from #pa_cv x option (keepfixed plan);
         update x set x.dbname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.dbname), x.schname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.schname), x.objname_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = x.objname) from #pa_ix x option (keepfixed plan);
         insert SqlBLT.ref_qplan_column (colname, dbname_id, schname_id, objname_id)
         select x.colname, x.dbname_id, x.schname_id, x.objname_id
         from  (select dbname_id, schname_id, objname_id, colname from #pa_col union select dbname_id, schname_id, objname_id, colname from #pa_cv where colname is not null) x
         where  not exists (select 1 from SqlBLT.ref_qplan_column c where c.colname = x.colname and exists (select c.dbname_id, c.schname_id, c.objname_id intersect select x.dbname_id, x.schname_id, x.objname_id)) option (keepfixed plan);
         update x set x.qplan_column_id = c.qplan_column_id from #pa_col x join SqlBLT.ref_qplan_column c on c.colname = x.colname and exists (select c.dbname_id, c.schname_id, c.objname_id intersect select x.dbname_id, x.schname_id, x.objname_id) option (keepfixed plan);
         update x set x.qplan_column_id = c.qplan_column_id from #pa_cv x join SqlBLT.ref_qplan_column c on c.colname = x.colname and exists (select c.dbname_id, c.schname_id, c.objname_id intersect select x.dbname_id, x.schname_id, x.objname_id) where x.colname is not null option (keepfixed plan);
         insert SqlBLT.ref_qplan_convert (qplan_column_id, expression, convert_issue_id, to_type_id)
         select distinct x.qplan_column_id, x.expression, x.issue_id, x.to_type_id
         from   #pa_cv x
         where  not exists (select 1 from SqlBLT.ref_qplan_convert v where v.convert_issue_id = x.issue_id and v.expression = x.expression and exists (select v.to_type_id, v.qplan_column_id intersect select x.to_type_id, x.qplan_column_id)) option (keepfixed plan);
         update x set x.qplan_convert_id = v.qplan_convert_id
         from   #pa_cv x join SqlBLT.ref_qplan_convert v on v.convert_issue_id = x.issue_id and v.expression = x.expression and exists (select v.to_type_id, v.qplan_column_id intersect select x.to_type_id, x.qplan_column_id) option (keepfixed plan);
         insert SqlBLT.ref_qplan_index (indexname, dbname_id, schname_id, objname_id)
         select distinct x.indexname, x.dbname_id, x.schname_id, x.objname_id
         from   #pa_ix x
         where  not exists (select 1 from SqlBLT.ref_qplan_index i where i.indexname = x.indexname and exists (select i.dbname_id, i.schname_id, i.objname_id intersect select x.dbname_id, x.schname_id, x.objname_id)) option (keepfixed plan);
         update x set x.qplan_index_id = i.qplan_index_id
         from   #pa_ix x join SqlBLT.ref_qplan_index i on i.indexname = x.indexname and exists (select i.dbname_id, i.schname_id, i.objname_id intersect select x.dbname_id, x.schname_id, x.objname_id) option (keepfixed plan);
      end

      /* the text values of the combinations, each stored once, in the transaction of the combinations */
      if @qa_tran = 1 and @@trancount = 0 begin transaction;
      insert SqlBLT.ref_qplan_value (qplan_value)
      select x.v
      from  (select v = plan_guide_db from #pa union select plan_guide_name from #pa union select convert(nvarchar(128), non_parallel_plan_reason) from #pa
             union select convert(nvarchar(128), optm_early_abort_reason) from #pa) x
      where  x.v is not null and not exists (select 1 from SqlBLT.ref_qplan_value r where r.qplan_value = x.v) option (keepfixed plan);
      update a
      set    a.plan_guide_db_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = a.plan_guide_db)
           , a.plan_guide_name_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = a.plan_guide_name)
           , a.non_parallel_plan_reason_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = convert(nvarchar(128), a.non_parallel_plan_reason))
           , a.optm_early_abort_reason_id = (select r.qplan_value_id from SqlBLT.ref_qplan_value r where r.qplan_value = convert(nvarchar(128), a.optm_early_abort_reason))
      from   #pa a option (keepfixed plan);

      /* the combination of each plan: its values and the ids of its lists, in order */
      update a
      set    a.att_hash = hashbytes('MD5', concat(isnull(convert(nvarchar(1), a.use_plan), N''), N'|', isnull(a.plan_guide_db, N''), N'|', isnull(a.plan_guide_name, N''), N'|', isnull(a.non_parallel_plan_reason, ''), N'|'
                                                , isnull(convert(nvarchar(6), a.ce_model_version), N''), N'|', isnull(a.optm_early_abort_reason, ''), N'|', convert(nvarchar(6), a.no_join_predicates)
                                                , N'|C', isnull((select N',' + convert(nvarchar(11), x.qplan_column_id) from (select distinct qplan_column_id from #pa_col where handle = a.handle and qplan_column_id is not null) x order by x.qplan_column_id for xml path('')), N'')
                                                , N'|V', isnull((select N',' + convert(nvarchar(11), x.qplan_convert_id) from (select distinct qplan_convert_id from #pa_cv where handle = a.handle and qplan_convert_id is not null) x order by x.qplan_convert_id for xml path('')), N'')
                                                , N'|I', isnull((select N',' + convert(nvarchar(11), x.qplan_index_id) from (select distinct qplan_index_id from #pa_ix where handle = a.handle and qplan_index_id is not null) x order by x.qplan_index_id for xml path('')), N'')))
      from   #pa a option (keepfixed plan);
      /* a combination not stored yet, with its lists: in the same transaction, so that a combination never stands without them */
      insert SqlBLT.ref_qplan_attribute (qplanid, att_hash, use_plan, ce_model_version, no_join_predicates, plan_guide_db_id, plan_guide_name_id, non_parallel_plan_reason_id, optm_early_abort_reason_id)
      output inserted.qplan_att_id, inserted.qplanid, inserted.att_hash into #pa_new (qplan_att_id, qplanid, att_hash)
      select x.qplanid, x.att_hash, x.use_plan, x.ce_model_version, x.no_join_predicates, x.plan_guide_db_id, x.plan_guide_name_id, x.non_parallel_plan_reason_id, x.optm_early_abort_reason_id
      from  (select qplanid, att_hash, use_plan, ce_model_version, no_join_predicates, plan_guide_db_id, plan_guide_name_id, non_parallel_plan_reason_id, optm_early_abort_reason_id
                  , rn = row_number() over (partition by qplanid, att_hash order by handle) from #pa) x
      where  x.rn = 1 and not exists (select 1 from SqlBLT.ref_qplan_attribute r where r.qplanid = x.qplanid and r.att_hash = x.att_hash) option (keepfixed plan);
      if @@rowcount > 0
      begin
         insert SqlBLT.ref_qplan_att_no_statistics (qplan_att_id, qplan_column_id)
         select distinct n.qplan_att_id, c.qplan_column_id
         from   #pa_new n cross apply (select handle = min(a.handle) from #pa a where a.qplanid = n.qplanid and a.att_hash = n.att_hash) r join #pa_col c on c.handle = r.handle
         where  c.qplan_column_id is not null option (keepfixed plan);
         insert SqlBLT.ref_qplan_att_convert (qplan_att_id, qplan_convert_id)
         select distinct n.qplan_att_id, c.qplan_convert_id
         from   #pa_new n cross apply (select handle = min(a.handle) from #pa a where a.qplanid = n.qplanid and a.att_hash = n.att_hash) r join #pa_cv c on c.handle = r.handle
         where  c.qplan_convert_id is not null option (keepfixed plan);
         insert SqlBLT.ref_qplan_att_unmatched_index (qplan_att_id, qplan_index_id)
         select distinct n.qplan_att_id, c.qplan_index_id
         from   #pa_new n cross apply (select handle = min(a.handle) from #pa a where a.qplanid = n.qplanid and a.att_hash = n.att_hash) r join #pa_ix c on c.handle = r.handle
         where  c.qplan_index_id is not null option (keepfixed plan);
      end
      if @qa_tran = 1 commit transaction;
      update a set a.qplan_att_id = r.qplan_att_id from #pa a join SqlBLT.ref_qplan_attribute r on r.qplanid = a.qplanid and r.att_hash = a.att_hash option (keepfixed plan);

      /* the compile values of each plan */
      insert SqlBLT.ref_qplan_time (qplanid, compile_ms, compile_cpu_ms, compile_memory_kb, serial_desired_memory_kb, last_seen)
      select distinct a.qplanid, a.compile_ms, a.compile_cpu_ms, a.compile_memory_kb, a.serial_desired_memory_kb, @log_now
      from   #pa a
      where  not exists (select 1 from SqlBLT.ref_qplan_time t where t.qplanid = a.qplanid and exists (select t.compile_ms, t.compile_cpu_ms, t.compile_memory_kb, t.serial_desired_memory_kb intersect select a.compile_ms, a.compile_cpu_ms, a.compile_memory_kb, a.serial_desired_memory_kb)) option (keepfixed plan);
      update a set a.qplan_time_id = t.qplan_time_id from #pa a join SqlBLT.ref_qplan_time t on t.qplanid = a.qplanid and exists (select t.compile_ms, t.compile_cpu_ms, t.compile_memory_kb, t.serial_desired_memory_kb intersect select a.compile_ms, a.compile_cpu_ms, a.compile_memory_kb, a.serial_desired_memory_kb) option (keepfixed plan);
      update t
      set    t.last_seen = @log_now
      from   SqlBLT.ref_qplan_time t
      join   (select distinct qplan_time_id from #pa where qplan_time_id is not null) x on x.qplan_time_id = t.qplan_time_id
      where  t.last_seen <= dateadd(second, -60, @log_now) option (keepfixed plan);

      /* the rows of the run, and the statement texts of the run with their combinations */
      update s
      set    s.qplan_att_id = a.qplan_att_id, s.qplan_time_id = a.qplan_time_id
      from   #session s
      join   #pa a on a.handle = s.plan_handle + convert(binary(4), s.statement_start_offset) + convert(binary(4), s.statement_end_offset) option (keepfixed plan);
      insert #pa_q (sqltextid, qplan_att_id)
      select distinct k.sqltextid, s.qplan_att_id
      from   #session s
      join   SqlBLT.ref_sqltext_key k on k.sqltext_chash = s.sqltext_chash
      where  s.qplan_att_id is not null
      option (keepfixed plan);
      update l
      set    l.last_seen = @log_now
      from   #pa_q q
      join   SqlBLT.ref_query_qplan_attribute l on l.sqltextid = q.sqltextid and l.qplan_att_id = q.qplan_att_id
      where  l.last_seen <= dateadd(second, -60, @log_now)
      option (keepfixed plan);
      insert SqlBLT.ref_query_qplan_attribute (sqltextid, qplan_att_id, first_seen, last_seen)
      select q.sqltextid, q.qplan_att_id, @log_now, @log_now
      from   #pa_q q
      where  not exists (select 1 from SqlBLT.ref_query_qplan_attribute l where l.sqltextid = q.sqltextid and l.qplan_att_id = q.qplan_att_id)
      option (keepfixed plan);
   end try
   begin catch
      if @qa_tran = 1 and @@trancount > 0 rollback transaction;
      update #session set qplan_att_id = null, qplan_time_id = null where qplan_att_id is not null or qplan_time_id is not null option (keepfixed plan);
      insert #error (pass, dbid, error_number, error_message, session_row_id, session_id, BLT, now)
      values ('a1', null, error_number(), left(error_message(), 2048), null, 0, '', @now);
   end catch
end
set @u7 = sysdatetime();   /* plan attributes done */

/* the increments: the work of each row's request, and of its statement, in the poll's window, the time since the previous poll
   (at most @MaxPollGapSeconds; 0 for a first poll). A row is known when req_cpu_ms, req_logical_reads, req_phys_reads, req_writes,
   elapsed_ms and wait_time_ms are all present (a request that completed before the detail read has none); a row that is not
   gets no increments. The previous sample of a request (session_id, last_req_start_time) is its last known sample: an earlier row
   of it in this poll, else its SqlBLT.request_state row, written by an earlier poll at most a day ago. A counter's request increment
   (req_cpu_ms_inc, req_logical_reads_inc, req_phys_reads_inc, req_writes_inc) is its growth since the previous sample, or its
   whole value for a request without one (accrued since the request started), scaled to the window when it accrued over a longer
   time (after a collection gap, or for a request older than the observation), so that work done before the window is not
   attributed to it. req_wait_ms_inc is the growth of the wait since the previous sample when it is the same wait (same wait type,
   grown by at least the time between the samples less 2 seconds), scaled likewise, else the wait seen, at most the window. A
   statement is a run of consecutive samples of a request with the same sql_handle, statement_start_offset and statement_end_offset.
   Within a run the statement increments are the request's. On a run's first sample the counters' statement increments are null,
   as their growth since the previous sample may include other statements' work, and stmt_wait_ms_inc is the wait seen, at most
   the window: a wait in progress is the current statement's. */
declare @prev_poll datetime = (select max([now]) from SqlBLT.log_capture where [now] < @log_now);
declare @window_ms int = case when @prev_poll is null then 0 when datediff_big(millisecond, @prev_poll, @log_now) > @MaxPollGapSeconds * 1000 then @MaxPollGapSeconds * 1000
                              else datediff(millisecond, @prev_poll, @log_now) end;
create table #inc (
    id int not null primary key, smp_session_id smallint not null, smp_start datetime not null, known bit not null   /* smp_: the sample, for the request state */
  , smp_cpu bigint null, smp_lr bigint null, smp_pr bigint null, smp_wr bigint null, smp_wait bigint null, smp_wt nvarchar(256) collate database_default null
  , smp_h varbinary(64) null, smp_so int null, smp_eo int null
  , req_wait_ms_inc bigint null, req_cpu_ms_inc bigint null, req_logical_reads_inc bigint null, req_phys_reads_inc bigint null, req_writes_inc bigint null
  , stmt_wait_ms_inc bigint null, stmt_cpu_ms_inc bigint null, stmt_logical_reads_inc bigint null, stmt_phys_reads_inc bigint null, stmt_writes_inc bigint null);
with x as (
   select src = 1, s.id, s.session_id, last_req_start_time = convert(datetime, s.last_req_start_time), poll = @log_now
        , cpu = s.req_cpu_time, lr = s.req_logical_reads, pr = s.req_reads, wr = s.req_writes, wait = s.wait_time, wt = s.wait_type
        , h = s.sql_handle, so = s.statement_start_offset, eo = s.statement_end_offset, el = s.req_elapsed_ms
        , known = case when s.req_cpu_time >= 0 and s.req_logical_reads >= 0 and s.req_reads >= 0 and s.req_writes >= 0 and s.req_elapsed_ms >= 0 and s.wait_time >= 0 then 1 else 0 end
   from   #session s
   where  s.session_id is not null and s.last_req_start_time is not null
   union all
   select 0, 0, a.session_id, a.last_req_start, a.last_now, a.req_cpu_ms, a.req_logical_reads, a.req_phys_reads, a.req_writes, a.wait_time_ms, a.wait_type
        , a.sql_handle, a.stmt_start_offset, a.stmt_end_offset, null, 1
   from   (select distinct session_id, last_req_start_time = convert(datetime, last_req_start_time) from #session where session_id is not null and last_req_start_time is not null) k
   join   SqlBLT.request_state a on a.session_id = k.session_id and a.last_req_start = k.last_req_start_time
   where  a.last_now < @log_now and a.last_now >= dateadd(day, -1, @log_now))
, l as (
   select x.*
        , p_poll = lag(x.poll) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_wait = lag(x.wait) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_wt = lag(x.wt) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_cpu = lag(x.cpu) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_lr = lag(x.lr) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_pr = lag(x.pr) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_wr = lag(x.wr) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_h = lag(x.h) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_so = lag(x.so) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
        , p_eo = lag(x.eo) over (partition by x.session_id, x.last_req_start_time, x.known order by x.poll, x.src, x.id)
   from   x)
insert #inc (id, smp_session_id, smp_start, known, smp_cpu, smp_lr, smp_pr, smp_wr, smp_wait, smp_wt, smp_h, smp_so, smp_eo
           , req_wait_ms_inc, req_cpu_ms_inc, req_logical_reads_inc, req_phys_reads_inc, req_writes_inc, stmt_wait_ms_inc, stmt_cpu_ms_inc, stmt_logical_reads_inc, stmt_phys_reads_inc, stmt_writes_inc)
select l.id, l.session_id, l.last_req_start_time, l.known, l.cpu, l.lr, l.pr, l.wr, l.wait, l.wt, l.h, l.so, l.eo
     , i.wait_inc, i.cpu_inc, i.lr_inc, i.pr_inc, i.wr_inc
     , case when l.known = 0 then null when m.same = 1 then i.wait_inc when l.wait <= 0 then 0 when l.wait > @window_ms then @window_ms else l.wait end
     , case when m.same = 1 then i.cpu_inc end, case when m.same = 1 then i.lr_inc end, case when m.same = 1 then i.pr_inc end, case when m.same = 1 then i.wr_inc end
from   l
cross apply (select ms = datediff_big(millisecond, l.p_poll, l.poll)) d
cross apply (select r = case when d.ms is null or d.ms <= @window_ms then 1e0 else convert(float, @window_ms) / d.ms end
                  , r0 = case when l.el <= @window_ms then 1e0 else convert(float, @window_ms) / l.el end) f
cross apply (select same = case when l.known = 1 and l.p_poll is not null and l.h = l.p_h and l.so = l.p_so and l.eo = l.p_eo then 1 else 0 end) m
cross apply (select wait_inc = case when l.known = 0 then null when l.wait <= 0 then 0
                                    when l.p_poll is not null and l.wt = l.p_wt and l.p_wait > 0 and l.wait >= l.p_wait + d.ms - 2000 then convert(bigint, (l.wait - l.p_wait) * f.r)
                                    when l.wait > @window_ms then @window_ms else l.wait end
                  , cpu_inc = case when l.known = 0 then null when l.p_poll is not null and l.cpu >= l.p_cpu then convert(bigint, (l.cpu - l.p_cpu) * f.r) else convert(bigint, l.cpu * f.r0) end
                  , lr_inc = case when l.known = 0 then null when l.p_poll is not null and l.lr >= l.p_lr then convert(bigint, (l.lr - l.p_lr) * f.r) else convert(bigint, l.lr * f.r0) end
                  , pr_inc = case when l.known = 0 then null when l.p_poll is not null and l.pr >= l.p_pr then convert(bigint, (l.pr - l.p_pr) * f.r) else convert(bigint, l.pr * f.r0) end
                  , wr_inc = case when l.known = 0 then null when l.p_poll is not null and l.wr >= l.p_wr then convert(bigint, (l.wr - l.p_wr) * f.r) else convert(bigint, l.wr * f.r0) end) i
where  l.src = 1;

/* the rows */
insert into SqlBLT.sessions (id, BLT, session_id, blocked, topblock, req_status, session_status, open_trans, elapsed_ms, wait_time_ms, req_cpu_ms, req_logical_reads, req_phys_reads, req_writes, mem_used, command, conn_dbid, conn_db, auth_dbid, auth_db, sqltext_source, sqltext_objname, wait_dbid, wait_dbname, wait_schname, wait_objname, wait_object_type, wait_index_id, wait_indexname, wait_partition_number, wait_filename, wait_filepath, wait_object_id, wait_file_id, wait_resource, last_wait_type, now, connect_time, last_req_end_time, last_req_start_time, wait_type, task_wait_type, task_wait_ms, is_user, req_mode, tran_begin_time, ms_since_tran_begin_time, tran_name, is_implicit_tran, resource_type, resource_subtype, resource_description, resource_associated_entity_id, resource_lock_partition, statement_start_offset, statement_end_offset, query_hash, query_plan_hash, host_name, program_name, host_process_id, client_version, client_interface_name, login_name, tran_isolation_level, lock_timeout, deadlock_priority, net_transport, protocol_type, protocol_version, encrypt_option, auth_scheme, node_affinity, conn_packet_reads, conn_packet_writes, conn_last_read, conn_last_write, net_packet_size, client_net_address, client_tcp_port, local_net_address, local_tcp_port, sql_handle, secs_since_last_req_end, isdbccpage, waittype, qplan_key, plan_handle, sqltext_chash, qplan_chash, percent_complete, est_completion_time, pass, error_number, error_message, req_wait_ms_inc, req_cpu_ms_inc, req_logical_reads_inc, req_phys_reads_inc, req_writes_inc, stmt_wait_ms_inc, stmt_cpu_ms_inc, stmt_logical_reads_inc, stmt_phys_reads_inc, stmt_writes_inc, qplan_att_id, qplan_time_id)
select   s.id, s.BLT, s.session_id, blocking_session_id as blocked, top_session_id as topblock, req_status, session_status, open_tran_count as open_trans
       , req_elapsed_ms as elapsed_ms, wait_time as wait_time_ms, req_cpu_time as req_cpu_ms, req_logical_reads, req_reads as req_phys_reads
       , req_writes, memory_usage as mem_used, isnull(command, command_sysprocesses) as command
       , database_id as conn_dbid, db_name(database_id) as conn_db, auth_database_id as auth_dbid, db_name(auth_database_id) as auth_db
       , s.sqltext_source, s.sqltext_objname, wait_dbid, wait_dbname, wait_schname, wait_objname, wait_object_type, wait_index_id, wait_indexname, wait_partition_number
       , wait_filename, wait_filepath, wait_object_id, wait_file_id, wait_resource
       , last_wait_type
       , convert(datetime, s.now) as now
       , convert(datetime, connect_time) as connect_time
       , convert(datetime, last_req_end_time) as last_req_end_time
       , convert(datetime, last_req_start_time) as last_req_start_time
       , wait_type, task_wait_type, task_wait_ms
       , is_user_process as is_user
       , req_mode
       , convert(datetime, tran_begin_time) as tran_begin_time
       , ms_since_tran_begin_time, tran_name, is_implicit_tran
       , resource_type, resource_subtype, resource_description, resource_associated_entity_id, resource_lock_partition, statement_start_offset
       , statement_end_offset, query_hash, query_plan_hash, host_name, program_name, host_process_id, client_version, client_interface_name
       , login_name, tran_isolation_level, lock_timeout, deadlock_priority, net_transport, protocol_type, protocol_version, encrypt_option, auth_scheme
       , node_affinity, conn_packet_reads, conn_packet_writes
       , convert(datetime, conn_last_read) as conn_last_read
       , convert(datetime, conn_last_write) as conn_last_write
       , net_packet_size, client_net_address, client_tcp_port
       , local_net_address, local_tcp_port, sql_handle, secs_since_last_req_end
       , isdbccpage, waittype
       , s.qplan_key, s.plan_handle, s.sqltext_chash, s.qplan_chash, s.percent_complete, s.est_completion_time
       , e.pass, e.error_number, e.error_message
       , i.req_wait_ms_inc, i.req_cpu_ms_inc, i.req_logical_reads_inc, i.req_phys_reads_inc, i.req_writes_inc, i.stmt_wait_ms_inc, i.stmt_cpu_ms_inc, i.stmt_logical_reads_inc, i.stmt_phys_reads_inc, i.stmt_writes_inc
       , s.qplan_att_id, s.qplan_time_id
from     #session s
outer apply (select top (1) e.pass, e.error_number, e.error_message from #error e where e.session_row_id = s.id order by e.id) e
left join #inc i on i.id = s.id
order by case when top_session_id = 0 then 999999999 else top_session_id end, top_session_id, s.BLT, elapsed_ms desc
option (keepfixed plan);   /* the temp tables' row counts change every poll; without this the statement recompiles each time, and its compile is costly */

/* the blocking hierarchy's wait: child_wait_ms sums the wait_time_ms of the requests the row's session blocks, directly or
   through other blocked requests, child_wait_ms_inc their req_wait_ms_inc; a T row thus holds its whole chain, a B row that blocks
   others the part under it, a B or T row that blocks nothing 0; L rows keep null. A blocked request counts once for a session,
   whatever the number of rows of that session and of the sessions between them. A poll without a B or T row has nothing to
   compute */
if exists (select 1 from #session where BLT in ('B', 'T'))
begin
   with h as (
      select blocker = b.session_id, c.row_id, c.session_id, depth = 1
      from   (select distinct session_id from SqlBLT.session_base where [now] = @log_now and BLT in ('B', 'T')) b
      join   SqlBLT.session_base c on c.[now] = @log_now and c.BLT = 'B' and c.blocked = b.session_id and c.session_id <> b.session_id
      union all
      select h.blocker, c.row_id, c.session_id, h.depth + 1
      from   h
      join   SqlBLT.session_base c on c.[now] = @log_now and c.BLT = 'B' and c.blocked = h.session_id and c.session_id <> h.session_id
      where  h.depth < 64)
   , w as (select d.blocker, child_wait_ms = sum(isnull(c.wait_time_ms, 0)), child_wait_ms_inc = sum(isnull(c.req_wait_ms_inc, 0))
           from   (select distinct blocker, row_id from h) d
           join   SqlBLT.session_base c on c.[now] = @log_now and c.row_id = d.row_id
           group by d.blocker)
   update b
   set    b.child_wait_ms = isnull(w.child_wait_ms, 0), b.child_wait_ms_inc = isnull(w.child_wait_ms_inc, 0)
   from   SqlBLT.session_base b
   left join w on w.blocker = b.session_id
   where  b.[now] = @log_now and b.BLT in ('B', 'T')
   option (maxrecursion 64);
end

/* the request state: each request's last known sample, for the next poll's increments; requests not sampled for a day go, at the
   first poll of each hour */
update a
set    a.req_cpu_ms = k.smp_cpu, a.req_logical_reads = k.smp_lr, a.req_phys_reads = k.smp_pr, a.req_writes = k.smp_wr, a.wait_time_ms = k.smp_wait
     , a.wait_type = k.smp_wt, a.sql_handle = k.smp_h, a.stmt_start_offset = k.smp_so, a.stmt_end_offset = k.smp_eo, a.last_now = @log_now
from   (select i.*, rn = row_number() over (partition by i.smp_session_id, i.smp_start order by i.id desc) from #inc i where i.known = 1) k
join   SqlBLT.request_state a on a.session_id = k.smp_session_id and a.last_req_start = k.smp_start
where  k.rn = 1
option (keepfixed plan);
insert SqlBLT.request_state (session_id, last_req_start, req_cpu_ms, req_logical_reads, req_phys_reads, req_writes, wait_time_ms, wait_type, sql_handle, stmt_start_offset, stmt_end_offset, last_now)
select k.smp_session_id, k.smp_start, k.smp_cpu, k.smp_lr, k.smp_pr, k.smp_wr, k.smp_wait, k.smp_wt, k.smp_h, k.smp_so, k.smp_eo, @log_now
from   (select i.*, rn = row_number() over (partition by i.smp_session_id, i.smp_start order by i.id desc) from #inc i where i.known = 1) k
where  k.rn = 1 and not exists (select 1 from SqlBLT.request_state a where a.session_id = k.smp_session_id and a.last_req_start = k.smp_start)
option (keepfixed plan);
if @prev_poll is null or datediff(hour, @prev_poll, @log_now) > 0 delete SqlBLT.request_state where last_now < dateadd(day, -1, @log_now);

declare @version char(13) = (select top (1) version from SqlBLT.config_version order by installed desc, version desc);
/* the run row */
insert into SqlBLT.log_capture ([now], version, rows_returned, duration_ms, ms_classify, ms_detail, ms_resolve, ms_cache, ms_capture, cycles
                      , ms_text_fetch, ms_plan_fetch, plans_fetched, plans_skipped, texts_parsed, text_chars_parsed, ms_text_parse
                      , plans_parsed, plan_chars_parsed, plan_chars_max, ms_plan_parse, ms_plan_parse_max, ms_store, window_ms, ms_missing_index, missing_indexes, ms_qplan_attribute)
select @log_now, @version, (select count(*) from #session), datediff(millisecond, @now, sysdatetime())
     , datediff(millisecond, @t0, @t1), datediff(millisecond, @t1, @t2), datediff(millisecond, @t2, @t3)
     , datediff(millisecond, @t3, @t4), datediff(millisecond, @u7, sysdatetime()), @cycles
     , datediff(millisecond, @t3, @tp0), datediff(millisecond, @tp0, @tp1), @plans_fetched, @plans_skipped, @texts_parsed, @text_chars, datediff(millisecond, @u0, @u1)
     , @plans_parsed, @plan_chars, @plan_chars_max, datediff(millisecond, @u3, @u4), @ms_plan_parse_max, datediff(millisecond, @u1, @u2) + datediff(millisecond, @u4, @u5), @window_ms
     , case when @CaptureMissingIndexes = 1 then datediff(millisecond, @u5, @u6) end, @missing_indexes
     , case when @QPlanLogAttributes = 1 then datediff(millisecond, @u6, @u7) end;

/* the errors */
insert into SqlBLT.log_capture_error ([now], id, pass, dbid, error_number, error_message, session_row_id, session_id, BLT)
select @log_now, id, pass, dbid, error_number, error_message, session_row_id, session_id, BLT from #error;

set lock_timeout -1;
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.Collect';
/*[[ SqlBLT.MaintainPartitions ]]
/* SqlBLT.MaintainPartitions
   The daily maintenance of the SqlBLT tables: partition management and retention of the partitioned tables, the reference counts
   of the rows truncated, the texts and plans that no row references any more, then the size log. It is the third step of job
   SqlBLT_Aggregate, written to be executed often: an execution exits at once unless it is the first to start at or after
   @DailyCleanupAfterHour on the current day, which it reads from SqlBLT.log_maintenance (an execution that does the work writes
   its row there first), or follows a failed one of that day within @MaxRetriesPerDay. The partition work is set by
   SqlBLT.config_partition, which has a row per partition function: boundary_period (day, month or year: the period from one
   boundary to the next), future_boundaries (the number of boundaries kept ahead of now) and partitions_retained (the number of
   partitions before the current one that keep their rows; 0 = every partition). The tables of a function are read from the
   catalog. That execution does five things, in this order.
   1 The future boundaries. Each function gets the boundaries of the periods that start after now, until it has
     future_boundaries of them: the rows of those periods each find their partition, and the last partition stays empty.
     Boundaries after the last of them are merged away, highest first, while no table holds rows on either side.
   2 The retention. The tables are taken in turn. With partitions_retained = n the current partition and the n before it keep
     their rows; every older partition that holds rows is truncated, one at a time, oldest first. The references that the rows
     of a partition of SqlBLT.session_base, agg_second, agg_minute, agg_hour or agg_day hold to texts, plans and dictionary
     values are counted before its truncation and taken off SqlBLT.ref_counts after it, 4,000 counts per transaction; a count
     that reaches 0 loses its row. A failure between the two leaves counts too high, never too low.
   3 The texts and plans without a reference. With @DeleteOrphanedSQLText = 1 the SqlBLT.ref_sqltext rows that have no row in
     SqlBLT.ref_counts are deleted with their SqlBLT.ref_sqltext_key rows, and the statement references of SqlBLT.ref_request to
     them are set to null; @DeleteOrphanedQPlans = 1 does the same for SqlBLT.ref_qplan with SqlBLT.ref_qplan_key and
     SqlBLT.ref_qplan_hash. The missing index recommendations of a text (SqlBLT.ref_query_missing_index) are deleted with it,
     and then the indexes of SqlBLT.ref_missing_index that no row names any more. The attributes of a plan (SqlBLT.ref_qplan_attribute
     with its three lists, SqlBLT.ref_qplan_time, SqlBLT.ref_query_qplan_attribute) are deleted with the plan, then the columns,
     conversions and indexes that no list names any more, and the rows of SqlBLT.ref_qplan_time last seen more than a day before
     the oldest row of SqlBLT.session_base. Only a text or plan as old as the newest one
     that has a count is looked at: a newer one may belong to a poll in flight, which writes it before the rows that reference
     it. They are deleted 2,000 at a time, each batch one transaction that deletes the key rows first: a poll that meets one of
     them again waits for the batch and then stores it anew. A batch for which a count has appeared meanwhile, or whose delete
     a foreign key refuses, is left for the next execution. No other table is read for these deletes, unless the foreign keys
     are in place (SqlBLT.SetForeignKeys): then SQL Server itself checks every referencing table for each delete statement.
   4 The past boundaries. The boundaries below the oldest partition retained are merged away, lowest first, while no table holds
     rows on either side; a function that keeps every partition keeps its boundaries.
   5 The sizes. SqlBLT.size_table gets a row for every SqlBLT table and SqlBLT.size_partition one for every time partition of a
     partitioned table that holds rows, both with the execution's maint_id: the rows and, in KB, the space reserved, the data,
     the indexes and the unused space, counted as sp_spaceused counts them, as they are after the work above. A table that
     SqlBLT.size_object does not name yet is added to it, without a data type; a memory-optimized table has no pages and is
     left out. The rows of an execution are one transaction.
   The reference counts are rebuilt from the rows by the first execution that finds no rebuild in SqlBLT.log_maintenance, and by
   the execution of the day that @RebuildRefCountsDayOfMonth or @RebuildRefCountsDayOfWeek names. After the retention such an
   execution copies the counts as they are, counts the references of every row retained, and adds the difference to
   SqlBLT.ref_counts, so that the counts of the rows written meanwhile are kept; a poll in flight during the copy may be counted
   twice, which leaves its counts too high until the next rebuild. It takes nothing off for the partitions it truncates, as it
   counts the rows that remain. SqlBLT.log_maintenance records its time and the number of counts that differed from the rows
   (ref_rebuild_ms, ref_counts_corrected).
   A merge joins two partitions without rows, so it moves none. A split divides the last partition, which holds rows only when
   the procedure has not run for future_boundaries periods; they stay where they are, as the new boundaries lie after now.
   One execution runs at a time (application lock SqlBLT.MaintainPartitions). SqlBLT.log_maintenance gets one row per execution,
   with its totals, and SqlBLT.log_maintenance_partition one row per partition the execution worked on, numbered from 1 within
   the execution (part_id): a partition created by a split, a partition truncated, a partition whose boundary was merged away.
   The truncation of a partition and the merge of its boundary are one row. A failure is recorded in SqlBLT.log_maintenance and
   raised; a SqlBLT.config_partition that does not match the partition functions is such a failure. After a failed execution
   the next executions of that day try again, @MaxRetriesPerDay times at most (0 = none before the next day); an execution that
   ended without recording its outcome counts as a failed one. The log tables and the size tables are not partitioned and keep
   their rows.
   A parameter that is not passed takes its value from SqlBLT.config_setting (procedure_name MaintainPartitions), read at every
   execution. */
create procedure SqlBLT.MaintainPartitions
   @DailyCleanupAfterHour      tinyint = null   /* 0 to 23: the first execution at or after this hour of the day does the work; every other execution exits */
 , @DeleteOrphanedSQLText      bit     = null   /* 1 = delete the statement texts that no row references any more: those without a reference count in SqlBLT.ref_counts */
 , @DeleteOrphanedQPlans       bit     = null   /* 1 = delete the query plans that no row references any more: those without a reference count in SqlBLT.ref_counts */
 , @MaxRetriesPerDay           int     = null   /* after a failed execution: the number of further executions of that day that try again; 0 = none before the next day */
 , @RebuildRefCountsDayOfMonth tinyint = null   /* 1 to 31: the execution of that day of every month rebuilds the reference counts from the rows (in a month with fewer days: on its last day); 0 = no monthly rebuild */
 , @RebuildRefCountsDayOfWeek  tinyint = null   /* 1 = Monday to 7 = Sunday: the execution of that day of every week rebuilds the reference counts from the rows; 0 = no weekly rebuild */
as
begin
set nocount on;
/* the settings: a parameter that is not passed takes its value from SqlBLT.config_setting */
select @DailyCleanupAfterHour = isnull(@DailyCleanupAfterHour, (select value from SqlBLT.config_setting where procedure_name = N'MaintainPartitions' and setting_name = N'DailyCleanupAfterHour'))
     , @DeleteOrphanedSQLText = isnull(@DeleteOrphanedSQLText, (select value from SqlBLT.config_setting where procedure_name = N'MaintainPartitions' and setting_name = N'DeleteOrphanedSQLText'))
     , @DeleteOrphanedQPlans = isnull(@DeleteOrphanedQPlans, (select value from SqlBLT.config_setting where procedure_name = N'MaintainPartitions' and setting_name = N'DeleteOrphanedQPlans'))
     , @MaxRetriesPerDay = isnull(@MaxRetriesPerDay, (select value from SqlBLT.config_setting where procedure_name = N'MaintainPartitions' and setting_name = N'MaxRetriesPerDay'))
     , @RebuildRefCountsDayOfMonth = isnull(@RebuildRefCountsDayOfMonth, (select value from SqlBLT.config_setting where procedure_name = N'MaintainPartitions' and setting_name = N'RebuildRefCountsDayOfMonth'))
     , @RebuildRefCountsDayOfWeek = isnull(@RebuildRefCountsDayOfWeek, (select value from SqlBLT.config_setting where procedure_name = N'MaintainPartitions' and setting_name = N'RebuildRefCountsDayOfWeek'));
if @DailyCleanupAfterHour is null or @DailyCleanupAfterHour > 23 or @DeleteOrphanedSQLText is null or @DeleteOrphanedQPlans is null
   or @MaxRetriesPerDay is null or @MaxRetriesPerDay < 0 or @MaxRetriesPerDay > 100
   or @RebuildRefCountsDayOfMonth is null or @RebuildRefCountsDayOfMonth > 31 or @RebuildRefCountsDayOfWeek is null or @RebuildRefCountsDayOfWeek > 7
begin
   raiserror('SqlBLT.MaintainPartitions: @DailyCleanupAfterHour takes 0 to 23, @DeleteOrphanedSQLText and @DeleteOrphanedQPlans 0 or 1, @MaxRetriesPerDay 0 to 100, @RebuildRefCountsDayOfMonth 0 to 31, @RebuildRefCountsDayOfWeek 0 to 7; a parameter that is not passed takes its value from SqlBLT.config_setting, which must hold its row', 16, 1);
   return;
end
declare @now datetime = getdate(), @gate datetime, @version char(13) = (select top (1) version from SqlBLT.config_version order by installed desc, version desc);
set @gate = dateadd(hour, @DailyCleanupAfterHour, convert(datetime, convert(date, @now)));                   /* today at the hour */
if @now < @gate return;                                                                                      /* the hour has not come */
/* the executions of today that started at or after the hour: when one completed, or when more failed than @MaxRetriesPerDay lets
   follow, this execution exits */
declare @runs int, @done int, @open int, @lock int;
select @runs = count(*), @done = isnull(sum(case when outcome = 'completed' then 1 else 0 end), 0), @open = isnull(sum(case when outcome = 'started' then 1 else 0 end), 0)
from   SqlBLT.log_maintenance where started >= @gate;
if @done > 0 or (@open = 0 and @runs > @MaxRetriesPerDay) return;
exec @lock = sp_getapplock @Resource = N'SqlBLT.MaintainPartitions', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
if @lock < 0 return;                                                                                         /* another execution holds the lock */
/* no execution runs now: one that ended without recording its outcome (its session was killed, the server stopped) failed */
update SqlBLT.log_maintenance set outcome = 'failed', error_message = N'the execution ended without recording its outcome' where outcome = 'started';
select @runs = count(*), @done = isnull(sum(case when outcome = 'completed' then 1 else 0 end), 0) from SqlBLT.log_maintenance where started >= @gate;
if @done > 0 or @runs > @MaxRetriesPerDay                                                                    /* completed between the test and the lock, or no retry is left */
begin
   exec sp_releaseapplock @Resource = N'SqlBLT.MaintainPartitions', @LockOwner = N'Session';
   return;
end
declare @maint_id int, @cutoff datetime, @p int, @from datetime, @to datetime, @seq int, @table sysname, @fn sysname, @col sysname
      , @rows bigint, @t datetime2, @partitions int = 0, @rows_total bigint = 0, @nt_total int = 0, @np_total int = 0
      , @sql nvarchar(400), @msg nvarchar(2048), @what nvarchar(200) = N'-'
      , @edge datetime, @fid int, @unit char(1), @b datetime, @b2 datetime, @ps sysname, @fg sysname
      , @added int = 0, @merged int = 0, @part int = 0, @ms int, @missing nvarchar(1000) = N''
      , @rebuild bit = 0, @cut datetime, @kind tinyint, @ro smallint, @maxid int, @n int, @skipped int = 0, @ref_ms int, @ref_changed int;
/* the partition functions of SqlBLT.config_partition: the unit of their boundary_period (d day, m month, y year), the last
   boundary they must have (the start of the current period plus future_boundaries periods) and the cutoff of their retention
   (the start of the current period minus partitions_retained periods: a partition that ends at or before it is not retained;
   null when every partition is kept) */
declare @fns table (fn sysname not null primary key, fid int not null, unit char(1) not null, edge datetime not null, cutoff datetime null);
insert @fns (fn, fid, unit, edge, cutoff)
select c.function_name, f.function_id, x.unit
     , case x.unit when 'd' then dateadd(day, datediff(day, 0, @now) + c.future_boundaries, 0) when 'm' then dateadd(month, datediff(month, 0, @now) + c.future_boundaries, 0) else dateadd(year, datediff(year, 0, @now) + c.future_boundaries, 0) end
     , case when c.partitions_retained = 0 then null
            else case x.unit when 'd' then dateadd(day, datediff(day, 0, @now) - c.partitions_retained, 0) when 'm' then dateadd(month, datediff(month, 0, @now) - c.partitions_retained, 0) else dateadd(year, datediff(year, 0, @now) - c.partitions_retained, 0) end end
from   SqlBLT.config_partition c
join   sys.partition_functions f on f.name = c.function_name
cross apply (select unit = lower(left(c.boundary_period, 1))) x;
/* the tables of each function, from the catalog, with their partitioning column */
declare @tables table (seq int identity(1, 1) not null primary key, table_name sysname not null, fn sysname not null, col sysname not null);
insert @tables (table_name, fn, col)
select o.name, f.fn, c.name
from   @fns f
join   sys.partition_schemes s on s.function_id = f.fid
join   sys.indexes i on i.data_space_id = s.data_space_id and i.index_id in (0, 1)
join   sys.objects o on o.object_id = i.object_id and o.schema_id = schema_id('SqlBLT') and o.type = 'U'
join   sys.index_columns ic on ic.object_id = i.object_id and ic.index_id = i.index_id and ic.partition_ordinal = 1
join   sys.columns c on c.object_id = ic.object_id and c.column_id = ic.column_id
order by o.name;
/* the table of a function that has one: named in the rows of the function's splits and merges */
declare @one table (fn sysname not null primary key, table_name sysname null);
insert @one (fn, table_name) select fn, case when count(*) = 1 then min(table_name) end from @tables group by fn;
declare @due table (partition_number int not null primary key, range_from datetime not null, range_to datetime not null);
/* the size log: the rows and the pages of every partition of every index of the SqlBLT tables */
declare @size table (object_id int not null, index_id int not null, partition_number int not null, rows bigint not null, reserved bigint not null, used bigint not null, data bigint not null
                   , primary key clustered (object_id, index_id, partition_number));
create table #ids (id int not null primary key);
create table #batch (id int not null primary key);
/* reference counts to add to SqlBLT.ref_counts (negative: to take off), the batch of them in hand, and the counts as they were */
create table #cnt (objid smallint not null, ref_objid smallint not null, ref_id int not null, n bigint not null, primary key clustered (objid, ref_objid, ref_id));
create table #cb (objid smallint not null, ref_objid smallint not null, ref_id int not null, n bigint not null, primary key clustered (objid, ref_objid, ref_id));
create table #old (objid smallint not null, ref_objid smallint not null, ref_id int not null, n bigint not null, primary key clustered (objid, ref_objid, ref_id));
/* the reference counts are rebuilt by the first execution that finds no rebuild in SqlBLT.log_maintenance, and on the day of the
   month (in a shorter month: its last day) or of the week (1 = Monday; day 0 of datetime is a Monday) that the settings name */
declare @dom int = day(@now), @last int = day(eomonth(@now)), @dow int = datediff(day, 0, @now) % 7 + 1;
if not exists (select 1 from SqlBLT.log_maintenance where outcome = 'completed' and ref_rebuild_ms is not null)
   or (@RebuildRefCountsDayOfMonth > 0 and @dom = case when @RebuildRefCountsDayOfMonth > @last then @last else @RebuildRefCountsDayOfMonth end)
   or (@RebuildRefCountsDayOfWeek > 0 and @dow = @RebuildRefCountsDayOfWeek)
   set @rebuild = 1;
/* a deadlock with the capture or the aggregation ends this execution, not theirs: it is retried */
set deadlock_priority low;
insert SqlBLT.log_maintenance (started, version, outcome) values (@now, @version, 'started');
set @maint_id = scope_identity();
begin try
   /* SqlBLT.config_partition must name existing partition functions and hold a row for the function of every partitioned SqlBLT table */
   set @what = N'SqlBLT.config_partition';
   select @missing += N' ' + c.function_name from SqlBLT.config_partition c where not exists (select 1 from sys.partition_functions f where f.name = c.function_name);
   if @missing <> N'' raiserror('it names partition functions that do not exist:%s', 16, 1, @missing);
   select @missing += N' ' + f.name + N' (SqlBLT.' + o.name + N')'
   from   sys.partition_functions f
   join   sys.partition_schemes s on s.function_id = f.function_id
   join   sys.indexes i on i.data_space_id = s.data_space_id and i.index_id in (0, 1)
   join   sys.objects o on o.object_id = i.object_id and o.schema_id = schema_id('SqlBLT') and o.type = 'U'
   where  not exists (select 1 from SqlBLT.config_partition c where c.function_name = f.name);
   if @missing <> N'' raiserror('it has no row for the partition function of a SqlBLT table:%s', 16, 1, @missing);
   /* 1 the future boundaries: the boundaries of the periods that start after now and after the function's last boundary, up to
        the function's edge; then the boundaries after the edge, merged away highest first while no table holds rows on either side */
   set @fn = N'';
   while 1 = 1
   begin
      select top (1) @fn = fn, @fid = fid, @unit = unit, @edge = edge from @fns where fn > @fn order by fn;
      if @@rowcount = 0 break;
      select @b = max(convert(datetime, value)) from sys.partition_range_values where function_id = @fid;
      if @b is null or @b < @now set @b = @now;
      set @b = case @unit when 'd' then dateadd(day, datediff(day, 0, @b) + 1, 0) when 'm' then dateadd(month, datediff(month, 0, @b) + 1, 0) else dateadd(year, datediff(year, 0, @b) + 1, 0) end;
      while @b <= @edge
      begin
         set @what = N'the split of ' + @fn + N' at ' + convert(nvarchar(10), @b, 120);
         set @t = sysdatetime();
         set @ps = N'';
         while 1 = 1                                                                                             /* every scheme of the function names the filegroup of the new partition */
         begin
            select top (1) @ps = s.name
                 , @fg = (select top (1) g.name from sys.destination_data_spaces d join sys.filegroups g on g.data_space_id = d.data_space_id where d.partition_scheme_id = s.data_space_id order by d.destination_id desc)
            from   sys.partition_schemes s where s.function_id = @fid and s.name > @ps order by s.name;
            if @@rowcount = 0 break;
            set @sql = N'alter partition scheme ' + quotename(@ps) + N' next used ' + quotename(@fg) + N';';
            exec sp_executesql @sql;
         end
         set @sql = N'alter partition function ' + quotename(@fn) + N'() split range (''' + convert(nvarchar(23), @b, 126) + N''');';
         exec sp_executesql @sql;
         set @added += 1; set @part += 1;                                                                        /* the partition that starts at the new boundary: the last one */
         insert SqlBLT.log_maintenance_partition (maint_id, part_id, function_name, table_name, range_from, range_to, split_ms)
         values (@maint_id, @part, @fn, (select table_name from @one where fn = @fn), @b, null, datediff(millisecond, @t, sysdatetime()));
         set @b = case @unit when 'd' then dateadd(day, 1, @b) when 'm' then dateadd(month, 1, @b) else dateadd(year, 1, @b) end;
      end
      while 1 = 1
      begin
         select top (1) @p = boundary_id, @b = convert(datetime, value) from sys.partition_range_values where function_id = @fid order by boundary_id desc;
         if @@rowcount = 0 or @b <= @edge break;
         if exists (select 1 from sys.partition_schemes s join sys.indexes i on i.data_space_id = s.data_space_id join sys.partitions x on x.object_id = i.object_id and x.index_id = i.index_id
                    where s.function_id = @fid and x.partition_number in (@p, @p + 1) and x.rows > 0) break;
         set @what = N'the merge of ' + @fn + N' at ' + convert(nvarchar(10), @b, 120);
         set @t = sysdatetime();
         set @sql = N'alter partition function ' + quotename(@fn) + N'() merge range (''' + convert(nvarchar(23), @b, 126) + N''');';
         exec sp_executesql @sql;
         set @merged += 1; set @part += 1;                                                                       /* the partition that started at the boundary: the last one */
         insert SqlBLT.log_maintenance_partition (maint_id, part_id, function_name, table_name, range_from, range_to, merge_ms)
         values (@maint_id, @part, @fn, (select table_name from @one where fn = @fn), @b, null, datediff(millisecond, @t, sysdatetime()));
      end
   end
   /* 2 the retention */
   while exists (select 1 from @tables)
   begin
      select top (1) @seq = t.seq, @table = t.table_name, @fn = t.fn, @col = t.col, @cutoff = f.cutoff from @tables t join @fns f on f.fn = t.fn order by t.seq;
      delete @tables where seq = @seq;
      if @cutoff is null continue;                                                                                 /* partitions_retained = 0: every partition is kept */
      /* the partitions whose range ends at or before the cutoff: partition n of a RANGE RIGHT function holds the rows from boundary
         n - 1 up to boundary n, so such a partition lies before the partitions retained */
      delete @due;
      insert @due (partition_number, range_from, range_to)
      select hi.boundary_id, isnull(convert(datetime, lo.value), '17530101'), convert(datetime, hi.value)
      from   sys.partition_functions f
      join   sys.partition_range_values hi on hi.function_id = f.function_id
      left join sys.partition_range_values lo on lo.function_id = f.function_id and lo.boundary_id = hi.boundary_id - 1
      where  f.name = @fn and convert(datetime, hi.value) <= @cutoff;
      while exists (select 1 from @due)
      begin
         select top (1) @p = partition_number, @from = range_from, @to = range_to from @due order by partition_number;
         set @what = @table + N' partition ' + convert(nvarchar(10), @p);
         delete @due where partition_number = @p;
         set @t = sysdatetime();
         set @sql = N'select @n = count_big(*) from SqlBLT.' + quotename(@table) + N' where $partition.' + quotename(@fn) + N'(' + quotename(@col) + N') = @p;';
         exec sp_executesql @sql, N'@p int, @n bigint output', @p = @p, @n = @rows output;
         if @rows > 0
         begin
            /* the references of the partition's rows, counted before the truncation and taken off SqlBLT.ref_counts after it; an
               execution that rebuilds the counts leaves this out: the rebuild counts the rows that remain */
            truncate table #cnt;
            if @rebuild = 0
            begin
               if @table = N'session_base'
                  insert #cnt (objid, ref_objid, ref_id, n)
                  select 6, v.ref_objid, v.ref_id, -count_big(*)
                  from   SqlBLT.session_base r
                  cross apply (values (16, r.req_status_id), (16, r.session_status_id), (16, r.command_id), (16, r.conn_db_id), (16, r.auth_db_id), (16, r.sqltext_objname_id)
                                     , (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.wait_object_type_id), (16, r.wait_indexname_id), (16, r.wait_filename_id)
                                     , (16, r.wait_filepath_id), (16, r.wait_resource_id), (16, r.last_wait_type_id), (16, r.wait_type_id), (16, r.task_wait_type_id), (16, r.req_mode_id)
                                     , (16, r.tran_name_id), (16, r.resource_type_id), (16, r.resource_subtype_id), (16, r.resource_descr_id), (16, r.host_name_id), (16, r.program_name_id)
                                     , (16, r.client_interface_id), (16, r.login_name_id), (16, r.net_transport_id), (16, r.protocol_type_id), (16, r.encrypt_option_id), (16, r.auth_scheme_id)
                                     , (16, r.client_net_addr_id), (16, r.local_net_addr_id), (16, r.error_message_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
                  where  $partition.pfSqlBLT(r.[now]) = @p and v.ref_id > 0
                  group by v.ref_objid, v.ref_id;
               else if @table = N'agg_second'
                  insert #cnt (objid, ref_objid, ref_id, n)
                  select 7, v.ref_objid, v.ref_id, -count_big(*)
                  from   SqlBLT.agg_second r
                  cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                                     , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
                  where  $partition.pfSqlBLTSecond(r.agg_time) = @p and v.ref_id > 0
                  group by v.ref_objid, v.ref_id;
               else if @table = N'agg_minute'
                  insert #cnt (objid, ref_objid, ref_id, n)
                  select 8, v.ref_objid, v.ref_id, -count_big(*)
                  from   SqlBLT.agg_minute r
                  cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                                     , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
                  where  $partition.pfSqlBLTMinute(r.agg_time) = @p and v.ref_id > 0
                  group by v.ref_objid, v.ref_id;
               else if @table = N'agg_hour'
                  insert #cnt (objid, ref_objid, ref_id, n)
                  select 9, v.ref_objid, v.ref_id, -count_big(*)
                  from   SqlBLT.agg_hour r
                  cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                                     , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
                  where  $partition.pfSqlBLTHour(r.agg_time) = @p and v.ref_id > 0
                  group by v.ref_objid, v.ref_id;
               else if @table = N'agg_day'
                  insert #cnt (objid, ref_objid, ref_id, n)
                  select 10, v.ref_objid, v.ref_id, -count_big(*)
                  from   SqlBLT.agg_day r
                  cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                                     , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
                  where  $partition.pfSqlBLTDay(r.agg_time) = @p and v.ref_id > 0
                  group by v.ref_objid, v.ref_id;
            end
            set @sql = N'truncate table SqlBLT.' + quotename(@table) + N' with (partitions (' + convert(nvarchar(10), @p) + N'));';
            exec sp_executesql @sql;
            /* the counts of #cnt added to SqlBLT.ref_counts (a negative count is taken off), 4,000 at a time in the order of the key, each
               batch one transaction; a count that reaches 0 loses its row */
            while exists (select 1 from #cnt)
            begin
               truncate table #cb;
               with t as (select top (4000) objid, ref_objid, ref_id, n from #cnt order by objid, ref_objid, ref_id)
               delete from t output deleted.objid, deleted.ref_objid, deleted.ref_id, deleted.n into #cb (objid, ref_objid, ref_id, n);
               begin transaction;
               insert SqlBLT.ref_counts (objid, ref_objid, ref_id, ref_count)
               select b.objid, b.ref_objid, b.ref_id, 0 from #cb b
               where  b.n > 0 and not exists (select 1 from SqlBLT.ref_counts x with (updlock, holdlock, forceseek) where x.objid = b.objid and x.ref_objid = b.ref_objid and x.ref_id = b.ref_id);
               update x set x.ref_count += b.n from #cb b join SqlBLT.ref_counts x with (forceseek) on x.objid = b.objid and x.ref_objid = b.ref_objid and x.ref_id = b.ref_id;
               delete x from #cb b join SqlBLT.ref_counts x with (forceseek) on x.objid = b.objid and x.ref_objid = b.ref_objid and x.ref_id = b.ref_id where x.ref_count <= 0;
               commit transaction;
            end
            set @part += 1;
            insert SqlBLT.log_maintenance_partition (maint_id, part_id, function_name, table_name, range_from, range_to, truncate_ms, rows_truncated)
            values (@maint_id, @part, @fn, @table, nullif(@from, '17530101'), @to, datediff(millisecond, @t, sysdatetime()), @rows);
            set @partitions += 1; set @rows_total += @rows;
         end
      end
   end
   /* the reference counts rebuilt from the rows, by an execution that rebuilds them: the counts as they are, are copied; then the
      references of the rows are counted, those of SqlBLT.session_base up to the time the copy ended (a poll that starts later
      adds its own counts); the difference is added to SqlBLT.ref_counts, so that a count added meanwhile is kept */
   if @rebuild = 1
   begin
      set @what = N'the rebuild of the reference counts';
      set @t = sysdatetime();
      truncate table #old; truncate table #cnt;
      insert #old (objid, ref_objid, ref_id, n) select objid, ref_objid, ref_id, ref_count from SqlBLT.ref_counts;
      set @cut = getdate();
      insert #cnt (objid, ref_objid, ref_id, n)
      select 6, v.ref_objid, v.ref_id, count_big(*)
      from   SqlBLT.session_base r
      cross apply (values (16, r.req_status_id), (16, r.session_status_id), (16, r.command_id), (16, r.conn_db_id), (16, r.auth_db_id), (16, r.sqltext_objname_id)
                         , (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.wait_object_type_id), (16, r.wait_indexname_id), (16, r.wait_filename_id)
                         , (16, r.wait_filepath_id), (16, r.wait_resource_id), (16, r.last_wait_type_id), (16, r.wait_type_id), (16, r.task_wait_type_id), (16, r.req_mode_id)
                         , (16, r.tran_name_id), (16, r.resource_type_id), (16, r.resource_subtype_id), (16, r.resource_descr_id), (16, r.host_name_id), (16, r.program_name_id)
                         , (16, r.client_interface_id), (16, r.login_name_id), (16, r.net_transport_id), (16, r.protocol_type_id), (16, r.encrypt_option_id), (16, r.auth_scheme_id)
                         , (16, r.client_net_addr_id), (16, r.local_net_addr_id), (16, r.error_message_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
      where  r.[now] < @cut and v.ref_id > 0
      group by v.ref_objid, v.ref_id;
      insert #cnt (objid, ref_objid, ref_id, n)
      select 7, v.ref_objid, v.ref_id, count_big(*)
      from   SqlBLT.agg_second r
      cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                         , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
      where  v.ref_id > 0
      group by v.ref_objid, v.ref_id;
      insert #cnt (objid, ref_objid, ref_id, n)
      select 8, v.ref_objid, v.ref_id, count_big(*)
      from   SqlBLT.agg_minute r
      cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                         , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
      where  v.ref_id > 0
      group by v.ref_objid, v.ref_id;
      insert #cnt (objid, ref_objid, ref_id, n)
      select 9, v.ref_objid, v.ref_id, count_big(*)
      from   SqlBLT.agg_hour r
      cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                         , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
      where  v.ref_id > 0
      group by v.ref_objid, v.ref_id;
      insert #cnt (objid, ref_objid, ref_id, n)
      select 10, v.ref_objid, v.ref_id, count_big(*)
      from   SqlBLT.agg_day r
      cross apply (values (16, r.database_id), (16, r.wait_dbname_id), (16, r.wait_schname_id), (16, r.wait_objname_id), (16, r.program_name_id), (16, r.host_name_id)
                         , (16, r.login_name_id), (16, r.wait_type_id), (16, r.resource_type_id), (1, r.sqltextid), (3, r.qplanid)) v (ref_objid, ref_id)
      where  v.ref_id > 0
      group by v.ref_objid, v.ref_id;
      update c set c.n = c.n - o.n from #cnt c join #old o on o.objid = c.objid and o.ref_objid = c.ref_objid and o.ref_id = c.ref_id;
      insert #cnt (objid, ref_objid, ref_id, n)
      select o.objid, o.ref_objid, o.ref_id, -o.n from #old o
      where  not exists (select 1 from #cnt c where c.objid = o.objid and c.ref_objid = o.ref_objid and c.ref_id = o.ref_id);
      delete #cnt where n = 0;
      select @ref_changed = count(*) from #cnt;
      /* the counts of #cnt added to SqlBLT.ref_counts (a negative count is taken off), 4,000 at a time in the order of the key, each
         batch one transaction; a count that reaches 0 loses its row */
      while exists (select 1 from #cnt)
      begin
         truncate table #cb;
         with t as (select top (4000) objid, ref_objid, ref_id, n from #cnt order by objid, ref_objid, ref_id)
         delete from t output deleted.objid, deleted.ref_objid, deleted.ref_id, deleted.n into #cb (objid, ref_objid, ref_id, n);
         begin transaction;
         insert SqlBLT.ref_counts (objid, ref_objid, ref_id, ref_count)
         select b.objid, b.ref_objid, b.ref_id, 0 from #cb b
         where  b.n > 0 and not exists (select 1 from SqlBLT.ref_counts x with (updlock, holdlock, forceseek) where x.objid = b.objid and x.ref_objid = b.ref_objid and x.ref_id = b.ref_id);
         update x set x.ref_count += b.n from #cb b join SqlBLT.ref_counts x with (forceseek) on x.objid = b.objid and x.ref_objid = b.ref_objid and x.ref_id = b.ref_id;
         delete x from #cb b join SqlBLT.ref_counts x with (forceseek) on x.objid = b.objid and x.ref_objid = b.ref_objid and x.ref_id = b.ref_id where x.ref_count <= 0;
         commit transaction;
      end
      set @ref_ms = datediff(millisecond, @t, sysdatetime());
   end
   /* 3 the texts (kind 1), then the plans (kind 2), that no row references: those without a row in SqlBLT.ref_counts, among the ones
        as old as the newest one that has a count (the ids rise with time, and a poll writes a text or plan before the rows that
        reference it: a newer one may belong to a poll in flight) */
   set @kind = 0;
   while @kind < 2
   begin
      set @kind += 1;
      if (@kind = 1 and @DeleteOrphanedSQLText = 0) or (@kind = 2 and @DeleteOrphanedQPlans = 0) continue;
      set @what = case @kind when 1 then N'the texts that no row references' else N'the plans that no row references' end;
      set @ro = case @kind when 1 then 1 else 3 end;                                                              /* size_object.objid of ref_sqltext, of ref_qplan */
      select @maxid = max(isnull(x.m, 0))
      from   (values (6), (7), (8), (9), (10)) o (objid)
      cross apply (select m = max(c.ref_id) from SqlBLT.ref_counts c where c.objid = o.objid and c.ref_objid = @ro) x;
      truncate table #ids;
      if @kind = 1 insert #ids (id) select sqltextid from SqlBLT.ref_sqltext where sqltextid > 0 and sqltextid <= @maxid;
      else insert #ids (id) select qplanid from SqlBLT.ref_qplan where qplanid > 0 and qplanid <= @maxid;
      delete i from #ids i where exists (select 1 from SqlBLT.ref_counts c where c.ref_objid = @ro and c.ref_id = i.id) option (hash join);
      if not exists (select 1 from #ids) continue;
      /* the statement references of SqlBLT.ref_request to them */
      if @kind = 1
         update r
         set    r.sqltextid_first = case when f.id is null then r.sqltextid_first end, r.sqltextid_last = case when l.id is null then r.sqltextid_last end
         from   SqlBLT.ref_request r
         left join #ids f on f.id = r.sqltextid_first
         left join #ids l on l.id = r.sqltextid_last
         where  f.id is not null or l.id is not null;
      else update r set r.qplanid_last = null from SqlBLT.ref_request r join #ids i on i.id = r.qplanid_last;
      while 1 = 1
      begin
         truncate table #batch;
         insert #batch (id) select top (2000) id from #ids order by id;
         if @@rowcount = 0 break;
         delete i from #ids i join #batch b on b.id = i.id;
         begin try
            begin transaction;
            /* the key rows first, in statements of fewer than 5,000 rows, so that their locks are not escalated to a table lock */
            if @kind = 1
            begin
               while 1 = 1
               begin
                  delete top (4000) k from SqlBLT.ref_sqltext_key k join #batch b on b.id = k.sqltextid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) l from SqlBLT.ref_query_missing_index l join #batch b on b.id = l.sqltextid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) l from SqlBLT.ref_query_qplan_attribute l join #batch b on b.id = l.sqltextid;
                  if @@rowcount < 4000 break;
               end
            end
            else
            begin
               /* the attributes of the plans: the lists and the statements of their combinations, the combinations, the compile values */
               while 1 = 1
               begin
                  delete top (4000) x from SqlBLT.ref_qplan_att_no_statistics x join SqlBLT.ref_qplan_attribute a on a.qplan_att_id = x.qplan_att_id join #batch b on b.id = a.qplanid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) x from SqlBLT.ref_qplan_att_convert x join SqlBLT.ref_qplan_attribute a on a.qplan_att_id = x.qplan_att_id join #batch b on b.id = a.qplanid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) x from SqlBLT.ref_qplan_att_unmatched_index x join SqlBLT.ref_qplan_attribute a on a.qplan_att_id = x.qplan_att_id join #batch b on b.id = a.qplanid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) x from SqlBLT.ref_query_qplan_attribute x join SqlBLT.ref_qplan_attribute a on a.qplan_att_id = x.qplan_att_id join #batch b on b.id = a.qplanid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) a from SqlBLT.ref_qplan_attribute a join #batch b on b.id = a.qplanid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) t from SqlBLT.ref_qplan_time t join #batch b on b.id = t.qplanid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) h from SqlBLT.ref_qplan_hash h join #batch b on b.id = h.qplanid;
                  if @@rowcount < 4000 break;
               end
               while 1 = 1
               begin
                  delete top (4000) k from SqlBLT.ref_qplan_key k join #batch b on b.id = k.qplanid;
                  if @@rowcount < 4000 break;
               end
            end
            /* a count that has appeared for one of them, committed or not: a row references it again, and the batch is left */
            if exists (select 1 from #batch b join SqlBLT.ref_counts c with (nolock, forceseek) on c.objid in (6, 7, 8, 9, 10) and c.ref_objid = @ro and c.ref_id = b.id)
            begin
               rollback transaction;
               set @skipped += 1;
            end
            else
            begin
               /* no nested loops: with the foreign keys in place their check then reads each referencing table once per statement, not
                  once per row; executed as a batch of its own so that a plan the hints do not allow (error 8622) is caught here */
               set @sql = case @kind when 1 then N'delete t from SqlBLT.ref_sqltext t join #batch b on b.id = t.sqltextid option (hash join, merge join);'
                                     else N'delete q from SqlBLT.ref_qplan q join #batch b on b.id = q.qplanid option (hash join, merge join);' end;
               exec sp_executesql @sql;
               set @n = @@rowcount;
               if @kind = 1 set @nt_total += @n; else set @np_total += @n;
               commit transaction;
            end
         end try
         begin catch
            if @@trancount > 0 rollback transaction;
            if error_number() <> 547 throw;
            set @skipped += 1;                                                                                   /* a foreign key refused the delete: a row references one of them */
         end catch
      end
   end
   /* the missing index recommendations: the rows whose text or whose index is gone (a poll wrote the row while the other was being
      deleted), then the indexes that no row names any more */
   set @what = N'the missing index recommendations without a text';
   delete l from SqlBLT.ref_query_missing_index l where not exists (select 1 from SqlBLT.ref_sqltext t where t.sqltextid = l.sqltextid);
   delete l from SqlBLT.ref_query_missing_index l where not exists (select 1 from SqlBLT.ref_missing_index m where m.missing_index_id = l.missing_index_id);
   delete m from SqlBLT.ref_missing_index m where not exists (select 1 from SqlBLT.ref_query_missing_index l where l.missing_index_id = m.missing_index_id);
   /* the plan attributes: the rows whose plan, text, combination, column, conversion or index is gone (a poll wrote the row while the
      other was being deleted), then the columns, conversions and indexes that no list names any more, then the compile values that
      no row of SqlBLT.session_base names any more: those last seen more than a day before its oldest row */
   set @what = N'the plan attributes without a plan';
   delete a from SqlBLT.ref_qplan_attribute a where not exists (select 1 from SqlBLT.ref_qplan q where q.qplanid = a.qplanid);
   delete t from SqlBLT.ref_qplan_time t where not exists (select 1 from SqlBLT.ref_qplan q where q.qplanid = t.qplanid);
   delete l from SqlBLT.ref_query_qplan_attribute l where not exists (select 1 from SqlBLT.ref_qplan_attribute a where a.qplan_att_id = l.qplan_att_id) or not exists (select 1 from SqlBLT.ref_sqltext s where s.sqltextid = l.sqltextid);
   delete x from SqlBLT.ref_qplan_att_no_statistics x where not exists (select 1 from SqlBLT.ref_qplan_attribute a where a.qplan_att_id = x.qplan_att_id) or not exists (select 1 from SqlBLT.ref_qplan_column c where c.qplan_column_id = x.qplan_column_id);
   delete x from SqlBLT.ref_qplan_att_convert x where not exists (select 1 from SqlBLT.ref_qplan_attribute a where a.qplan_att_id = x.qplan_att_id) or not exists (select 1 from SqlBLT.ref_qplan_convert v where v.qplan_convert_id = x.qplan_convert_id);
   delete x from SqlBLT.ref_qplan_att_unmatched_index x where not exists (select 1 from SqlBLT.ref_qplan_attribute a where a.qplan_att_id = x.qplan_att_id) or not exists (select 1 from SqlBLT.ref_qplan_index i where i.qplan_index_id = x.qplan_index_id);
   delete v from SqlBLT.ref_qplan_convert v where not exists (select 1 from SqlBLT.ref_qplan_att_convert x where x.qplan_convert_id = v.qplan_convert_id);
   delete c from SqlBLT.ref_qplan_column c where not exists (select 1 from SqlBLT.ref_qplan_att_no_statistics x where x.qplan_column_id = c.qplan_column_id) and not exists (select 1 from SqlBLT.ref_qplan_convert v where v.qplan_column_id = c.qplan_column_id);
   delete i from SqlBLT.ref_qplan_index i where not exists (select 1 from SqlBLT.ref_qplan_att_unmatched_index x where x.qplan_index_id = i.qplan_index_id);
   /* the text values that no row names any more. A poll stores a value and the rows that name it in one transaction: the table lock
      waits for a poll in flight, so that no value is deleted before the rows that name it are committed */
   declare @qplan_values int;
   begin transaction;
   select @qplan_values = count(*) from SqlBLT.ref_qplan_value with (tablockx);
   delete v
   from   SqlBLT.ref_qplan_value v
   where  not exists (select 1 from SqlBLT.ref_qplan_attribute a where v.qplan_value_id in (a.plan_guide_db_id, a.plan_guide_name_id, a.non_parallel_plan_reason_id, a.optm_early_abort_reason_id))
     and  not exists (select 1 from SqlBLT.ref_qplan_column c where v.qplan_value_id in (c.dbname_id, c.schname_id, c.objname_id))
     and  not exists (select 1 from SqlBLT.ref_qplan_index i where v.qplan_value_id in (i.dbname_id, i.schname_id, i.objname_id))
     and  not exists (select 1 from SqlBLT.ref_qplan_convert x where v.qplan_value_id in (x.convert_issue_id, x.to_type_id));
   commit transaction;
   delete t from SqlBLT.ref_qplan_time t where t.last_seen < dateadd(day, -1, (select min([now]) from SqlBLT.session_base));
   /* 4 the past boundaries: the lowest boundary is merged away while the partition above it ends at or before the function's
        cutoff and no table holds rows on either side */
   set @fn = N'';
   while 1 = 1
   begin
      select top (1) @fn = fn, @fid = fid, @cutoff = cutoff from @fns where fn > @fn order by fn;
      if @@rowcount = 0 break;
      if @cutoff is null continue;
      while 1 = 1
      begin
         select @b = (select convert(datetime, value) from sys.partition_range_values where function_id = @fid and boundary_id = 1)
              , @b2 = (select convert(datetime, value) from sys.partition_range_values where function_id = @fid and boundary_id = 2);
         if @b2 is null or @b2 > @cutoff break;
         if exists (select 1 from sys.partition_schemes s join sys.indexes i on i.data_space_id = s.data_space_id join sys.partitions x on x.object_id = i.object_id and x.index_id = i.index_id
                    where s.function_id = @fid and x.partition_number in (1, 2) and x.rows > 0) break;
         set @what = N'the merge of ' + @fn + N' at ' + convert(nvarchar(10), @b, 120);
         set @t = sysdatetime();
         set @sql = N'alter partition function ' + quotename(@fn) + N'() merge range (''' + convert(nvarchar(23), @b, 126) + N''');';
         exec sp_executesql @sql;
         set @merged += 1; set @ms = datediff(millisecond, @t, sysdatetime());
         /* the partition that started at the boundary: the row of its truncation in this execution, or a row of its own */
         update SqlBLT.log_maintenance_partition set merge_ms = @ms where maint_id = @maint_id and function_name = @fn and range_from = @b;
         if @@rowcount = 0
         begin
            set @part += 1;
            insert SqlBLT.log_maintenance_partition (maint_id, part_id, function_name, table_name, range_from, range_to, merge_ms)
            values (@maint_id, @part, @fn, (select table_name from @one where fn = @fn), @b, @b2, @ms);
         end
      end
   end
   /* 5 the sizes, as they are after the work above. The pages are those of the allocation units of each partition (its rows, its
        large values, its row overflow), 8 KB each: data = the pages of the table's own rows with their large values, the indexes =
        the pages used beyond them, unused = the pages reserved and not used. A memory-optimized table has no pages: it is left out */
   set @what = N'the size log';
   insert @size (object_id, index_id, partition_number, rows, reserved, used, data)
   select p.object_id, p.index_id, p.partition_number, p.rows, sum(a.total_pages), sum(a.used_pages)
        , sum(case when p.index_id > 1 then 0 when a.type = 1 then a.data_pages else a.used_pages end)
   from   sys.tables t
   join   sys.partitions p on p.object_id = t.object_id
   cross apply (select u.type, u.total_pages, u.used_pages, u.data_pages from sys.allocation_units u where u.type in (1, 3) and u.container_id = p.hobt_id
                union all
                select u.type, u.total_pages, u.used_pages, u.data_pages from sys.allocation_units u where u.type = 2 and u.container_id = p.partition_id) a
   where  t.schema_id = schema_id('SqlBLT') and t.is_memory_optimized = 0
   group by p.object_id, p.index_id, p.partition_number, p.rows;
   begin transaction;
   /* a table that SqlBLT.size_object does not name yet: the next objid, no data type */
   insert SqlBLT.size_object (objid, objname)
   select (select isnull(max(objid), 0) from SqlBLT.size_object) + row_number() over (order by t.name), t.name
   from   sys.tables t
   where  t.object_id in (select object_id from @size)
     and  not exists (select 1 from SqlBLT.size_object o where o.objname = t.name collate database_default);
   insert SqlBLT.size_table (maint_id, objid, rows, reserved_kb, data_kb, index_kb, unused_kb)
   select @maint_id, o.objid, x.rows, x.reserved * 8, x.data * 8
        , case when x.used > x.data then (x.used - x.data) * 8 else 0 end, case when x.reserved > x.used then (x.reserved - x.used) * 8 else 0 end
   from  (select s.object_id, rows = sum(case when s.index_id < 2 then s.rows else 0 end), reserved = sum(s.reserved), used = sum(s.used), data = sum(s.data)
          from   @size s group by s.object_id) x
   join   sys.tables t on t.object_id = x.object_id
   join   SqlBLT.size_object o on o.objname = t.name collate database_default
   option (recompile);
   /* the time partitions of the tables on a partition scheme, with the indexes partitioned as the table is: partition n holds the
      rows from boundary n - 1 up to boundary n; a partition without rows and without pages gets no row */
   insert SqlBLT.size_partition (maint_id, objid, part_id, range_from, range_to, rows, reserved_kb, data_kb, index_kb, unused_kb)
   select @maint_id, o.objid, row_number() over (partition by o.objid order by x.partition_number), convert(datetime, lo.value), convert(datetime, hi.value)
        , x.rows, x.reserved * 8, x.data * 8
        , case when x.used > x.data then (x.used - x.data) * 8 else 0 end, case when x.reserved > x.used then (x.reserved - x.used) * 8 else 0 end
   from  (select s.object_id, ps.function_id, s.partition_number
               , rows = sum(case when s.index_id < 2 then s.rows else 0 end), reserved = sum(s.reserved), used = sum(s.used), data = sum(s.data)
          from   @size s
          join   sys.indexes b on b.object_id = s.object_id and b.index_id in (0, 1)
          join   sys.partition_schemes ps on ps.data_space_id = b.data_space_id
          join   sys.indexes i on i.object_id = s.object_id and i.index_id = s.index_id and i.data_space_id = b.data_space_id
          group by s.object_id, ps.function_id, s.partition_number
          having sum(case when s.index_id < 2 then s.rows else 0 end) > 0 or sum(s.reserved) > 0) x
   join   sys.tables t on t.object_id = x.object_id
   join   SqlBLT.size_object o on o.objname = t.name collate database_default
   left join sys.partition_range_values lo on lo.function_id = x.function_id and lo.boundary_id = x.partition_number - 1
   left join sys.partition_range_values hi on hi.function_id = x.function_id and hi.boundary_id = x.partition_number
   option (recompile);
   commit transaction;
   update a
   set    ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'completed', boundaries_split = @added, partitions_truncated = @partitions, boundaries_merged = @merged
        , rows_truncated = @rows_total, sqltext_deleted = @nt_total, qplans_deleted = @np_total, ref_rebuild_ms = @ref_ms, ref_counts_corrected = @ref_changed
   from   SqlBLT.log_maintenance a cross apply (select t = getdate()) e
   where  a.maint_id = @maint_id;
end try
begin catch
   if @@trancount > 0 rollback transaction;
   set @msg = N'error ' + convert(nvarchar(10), error_number()) + N' at ' + @what + N': ' + error_message();
   update a
   set    ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'failed', error_message = @msg, boundaries_split = @added, partitions_truncated = @partitions, boundaries_merged = @merged
        , rows_truncated = @rows_total, sqltext_deleted = @nt_total, qplans_deleted = @np_total
   from   SqlBLT.log_maintenance a cross apply (select t = getdate()) e
   where  a.maint_id = @maint_id;
   set deadlock_priority normal;
   exec sp_releaseapplock @Resource = N'SqlBLT.MaintainPartitions', @LockOwner = N'Session';
   raiserror('SqlBLT.MaintainPartitions: %s', 16, 1, @msg);
   return;
end catch
set deadlock_priority normal;
exec sp_releaseapplock @Resource = N'SqlBLT.MaintainPartitions', @LockOwner = N'Session';
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.MaintainPartitions';
/*[[ SqlBLT.Aggregate ]]
/* SqlBLT.Aggregate
   Computes the aggregate tables from SqlBLT.session_base in batches of polls, continuing from the last completed batch recorded in
   SqlBLT.log_aggregate. A batch takes the next @MaxPollsPerBatch polls of SqlBLT.log_capture (a poll's log row is written after its session_base
   rows, so a poll in the log is complete), reads their session_base rows, blocked requests (B), head blockers (T) and long-running
   requests (L) alike, groups them by every enabled set of SqlBLT.agg_set at each grain the set is stored at (a key of a dimension
   the set lacks is -1, the BLT key '-'), and adds the result to SqlBLT.agg_second, agg_minute, agg_hour and agg_day: rows that
   exist are updated (sums added, maxima compared), the rest inserted. The requests of the batch's rows (session_id and
   last_req_start_time) are catalogued in SqlBLT.ref_request, which gives the request dimension its key and keeps each
   request's first and last poll and statement. Every key of a row inserted into an aggregate table that names a dictionary value,
   a text or a plan is one reference: the batch adds them to the reference counts in SqlBLT.ref_counts, in its transaction.
   The work measures are sums of the increments SqlBLT.Collect stores with each row, its request's and its statement's work in the
   poll's window: wait_ms, cpu_ms, logical_reads, physical_reads and writes sum the request increments (req_wait_ms_inc,
   req_cpu_ms_inc, req_logical_reads_inc, req_phys_reads_inc, req_writes_inc), stmt_wait_ms, stmt_cpu_ms, stmt_logical_reads,
   stmt_physical_reads and stmt_writes the statement increments (stmt_wait_ms_inc, stmt_cpu_ms_inc, stmt_logical_reads_inc,
   stmt_phys_reads_inc, stmt_writes_inc); child_wait_ms sums child_wait_ms_inc, the wait in the window of the requests blocked under
   the rows' sessions, and child_wait_ms_max is the largest child_wait_ms sampled. On the first sample of a statement the row's statement increments of CPU, reads and
   writes are null, as their growth since the previous sample may include other statements' work: with @StatementFirstSampleNull
   = 1 such a row adds nothing to stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads and stmt_writes, with 0 it adds its request
   increments to them. A statement sum is null while no row of the group has added to it. A sample's weight in session_seconds is
   its poll's window (SqlBLT.log_capture.window_ms, in whole seconds). A row without known counters (the request completed before the
   detail read of the poll) counts as a sample and adds no work and no maxima.
   A batch is one transaction; a failure is logged in SqlBLT.log_aggregate, raised, and repeated by the next execution. One
   execution runs up to @MaxBatches batches and stops when no polls remain; one execution runs at a time (application lock
   SqlBLT.Aggregate). The statements on the work tables keep their plans across batches (KEEPFIXED PLAN), with forced seeks
   into the aggregate tables, so that a batch does not recompile them when the row counts change and a plan compiled while the
   tables were small stays right when they are large. An update names the partition it writes beside that seek
   ($PARTITION.<function>(agg_time) = $PARTITION.<function>(a bucket of the batch)), one partition at a time: a batch whose
   buckets lie in two partitions updates the first, then the second. A parameter that is not passed takes its value from
   SqlBLT.config_setting (procedure_name Aggregate), read at every execution; @StartFromPoll is not a setting. */
create procedure SqlBLT.Aggregate
   @MaxPollsPerBatch          int      = null  /* polls per batch */
 , @MaxBatches                int      = null  /* batches per execution */
 , @StatementFirstSampleNull  bit      = null  /* statement sums: 1 = the first sample of a statement adds nothing to stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads and stmt_writes, 0 = it adds its request increments */
 , @StartFromPoll             datetime = null  /* when no batch has completed yet: the first poll to aggregate; null = the oldest poll in SqlBLT.log_capture */
as
begin
set nocount on;
/* the settings: a parameter that is not passed takes its value from SqlBLT.config_setting */
select @MaxPollsPerBatch = isnull(@MaxPollsPerBatch, (select value from SqlBLT.config_setting where procedure_name = N'Aggregate' and setting_name = N'MaxPollsPerBatch'))
     , @MaxBatches = isnull(@MaxBatches, (select value from SqlBLT.config_setting where procedure_name = N'Aggregate' and setting_name = N'MaxBatches'))
     , @StatementFirstSampleNull = isnull(@StatementFirstSampleNull, (select value from SqlBLT.config_setting where procedure_name = N'Aggregate' and setting_name = N'StatementFirstSampleNull'));
if isnull(@MaxPollsPerBatch, 0) < 1 or isnull(@MaxBatches, 0) < 1 or @StatementFirstSampleNull is null
begin
   raiserror('SqlBLT.Aggregate: @MaxPollsPerBatch and @MaxBatches take 1 or more; @StatementFirstSampleNull takes 0 or 1; a parameter that is not passed takes its value from SqlBLT.config_setting, which must hold its row', 16, 1);
   return;
end
declare @lock int;
exec @lock = sp_getapplock @Resource = N'SqlBLT.Aggregate', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
if @lock < 0 return;                                                                                         /* another execution holds the lock */
declare @after datetime, @from datetime, @to datetime, @polls int, @batch int = 0, @aggregate_id int, @version char(13) = (select top (1) version from SqlBLT.config_version order by installed desc, version desc)
      , @t0 datetime2, @t1 datetime2, @t2 datetime2, @rows int, @n1 int, @n2 int, @n3 int, @n4 int, @msg nvarchar(2048), @pt datetime;
create table #polls (poll datetime not null primary key, gap_s int not null);
create table #r (session_id smallint not null, last_req_start_time datetime null, first_now datetime not null, last_now datetime not null, sqltextid_first int null, sqltextid_last int null, qplanid_last int null, request_id int null);
create clustered index ix_r on #r (session_id, last_req_start_time);
create table #w (
    poll datetime not null, row_id int not null
  , blt char(1) collate database_default not null, conn_db_id int not null, wait_dbname_id int not null, wait_schname_id int not null, wait_objname_id int not null, program_name_id int not null
  , sqltextid int not null, host_name_id int not null, login_name_id int not null, wait_type_id int not null, qplanid int not null, resource_type_id int not null, request_id int not null
  , gap_s int not null, wait_max bigint not null, elapsed_max bigint not null
  , wait_ms bigint not null, cpu_ms bigint not null, logical_reads bigint not null, physical_reads bigint not null, writes bigint not null
  , has_stmt_wait tinyint not null, stmt_wait_ms bigint not null
  , has_stmt tinyint not null, stmt_cpu_ms bigint not null, stmt_logical_reads bigint not null, stmt_physical_reads bigint not null, stmt_writes bigint not null
  , child_wait_ms bigint not null, child_wait_max bigint not null
  , primary key clustered (poll, row_id));
create table #g (
    grain tinyint not null, agg_time datetime not null, set_id smallint not null
  , blt char(1) collate database_default not null, database_id int not null, wait_dbname_id int not null, wait_schname_id int not null, wait_objname_id int not null, program_name_id int not null, sqltextid int not null, host_name_id int not null, login_name_id int not null, wait_type_id int not null, qplanid int not null, resource_type_id int not null, request_id int not null
  , samples int not null, polls_present int not null, sessions_max int not null, session_seconds bigint not null, wait_ms bigint not null, wait_ms_max bigint not null
  , elapsed_ms_max bigint not null, cpu_ms bigint not null, logical_reads bigint not null, physical_reads bigint not null, writes bigint not null
  , stmt_wait_ms bigint null, stmt_cpu_ms bigint null, stmt_logical_reads bigint null, stmt_physical_reads bigint null, stmt_writes bigint null
  , child_wait_ms bigint not null, child_wait_ms_max bigint not null
  , primary key clustered (grain, agg_time, set_id, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id));
/* the keys of the rows a batch inserts, and their references counted */
create table #n (objid smallint not null, database_id int not null, wait_dbname_id int not null, wait_schname_id int not null, wait_objname_id int not null, program_name_id int not null, sqltextid int not null, host_name_id int not null, login_name_id int not null, wait_type_id int not null, qplanid int not null, resource_type_id int not null);
create table #c (objid smallint not null, ref_objid smallint not null, ref_id int not null, n int not null, primary key clustered (objid, ref_objid, ref_id));
while @batch < @MaxBatches
begin
   set @batch += 1;
   /* the window: the next polls after the last completed batch, each with its weight in whole seconds */
   select @after = max(polls_to) from SqlBLT.log_aggregate where outcome = 'completed';
   if @after is null set @after = case when @StartFromPoll is null then '19000101' else dateadd(millisecond, -5, @StartFromPoll) end;
   truncate table #polls;
   insert #polls (poll, gap_s) select top (@MaxPollsPerBatch) [now], case when window_ms > 0 then (window_ms + 500) / 1000 else 0 end from SqlBLT.log_capture where [now] > @after order by [now] option (keepfixed plan);
   if @@rowcount = 0 break;
   select @from = min(poll), @to = max(poll), @polls = count(*) from #polls option (keepfixed plan);
   insert SqlBLT.log_aggregate (started, version, polls_from, polls_to, polls, outcome) values (getdate(), @version, @from, @to, @polls, 'started');
   set @aggregate_id = scope_identity();
   begin try
      begin transaction;
      set @t0 = sysdatetime();
      truncate table #w; truncate table #g; truncate table #r; truncate table #n; truncate table #c;
      /* the requests of the window: each (session_id, last_req_start_time) with its first and last poll and statement in the
         window; new ones are catalogued, known ones have their last poll and statement moved on */
      insert #r (session_id, last_req_start_time, first_now, last_now, sqltextid_first, sqltextid_last, qplanid_last)
      select x.session_id, x.last_req_start_time, min(x.[now]), max(x.[now])
           , nullif(max(case when x.rn_first = 1 then isnull(x.sqltextid, -1) else -1 end), -1), nullif(max(case when x.rn_last = 1 then isnull(x.sqltextid, -1) else -1 end), -1), nullif(max(case when x.rn_last = 1 then isnull(x.qplanid, -1) else -1 end), -1)
      from   (select b.session_id, b.last_req_start_time, b.[now], b.sqltextid, b.qplanid
                   , rn_first = row_number() over (partition by b.session_id, b.last_req_start_time order by b.[now], b.row_id)
                   , rn_last = row_number() over (partition by b.session_id, b.last_req_start_time order by b.[now] desc, b.row_id desc)
              from   SqlBLT.session_base b
              join   #polls p on p.poll = b.[now]
              where  b.[now] >= @from and b.[now] <= @to and b.session_id is not null) x
      group by x.session_id, x.last_req_start_time
      option (keepfixed plan);
      update r
      set    r.last_now = case when w.last_now > r.last_now then w.last_now else r.last_now end
           , r.first_now = case when w.first_now < r.first_now then w.first_now else r.first_now end
           , r.sqltextid_last = case when w.last_now >= r.last_now then isnull(w.sqltextid_last, r.sqltextid_last) else r.sqltextid_last end
           , r.qplanid_last = case when w.last_now >= r.last_now then isnull(w.qplanid_last, r.qplanid_last) else r.qplanid_last end
           , r.sqltextid_first = case when w.first_now < r.first_now then isnull(w.sqltextid_first, r.sqltextid_first) else isnull(r.sqltextid_first, w.sqltextid_first) end
      from   SqlBLT.ref_request r
      join   #r w on w.session_id = r.session_id and (w.last_req_start_time = r.last_req_start or (w.last_req_start_time is null and r.last_req_start is null))
      option (keepfixed plan);
      insert SqlBLT.ref_request (session_id, last_req_start, first_now, last_now, sqltextid_first, sqltextid_last, qplanid_last)
      select w.session_id, w.last_req_start_time, w.first_now, w.last_now, w.sqltextid_first, w.sqltextid_last, w.qplanid_last
      from   #r w
      where  not exists (select 1 from SqlBLT.ref_request r where r.session_id = w.session_id and (w.last_req_start_time = r.last_req_start or (w.last_req_start_time is null and r.last_req_start is null)))
      option (keepfixed plan);
      update w
      set    w.request_id = r.request_id
      from   #r w
      join   SqlBLT.ref_request r on r.session_id = w.session_id and (w.last_req_start_time = r.last_req_start or (w.last_req_start_time is null and r.last_req_start is null))
      option (keepfixed plan);
      /* the session_base rows of the window, B, T and L, each with its poll's weight, its maxima when its counters are known, and its
         increments; a NULL key is read as -1 (BLT '-'). The statement sums take the statement increments, or with
         @StatementFirstSampleNull = 0 the request increments of a row on the first sample of its statement */
      insert #w (poll, row_id, blt, conn_db_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id
               , gap_s, wait_max, elapsed_max, wait_ms, cpu_ms, logical_reads, physical_reads, writes
               , has_stmt_wait, stmt_wait_ms, has_stmt, stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads, stmt_writes, child_wait_ms, child_wait_max)
      select b.[now], b.row_id, isnull(b.BLT, '-'), isnull(b.conn_db_id, -1), isnull(b.wait_dbname_id, -1), isnull(b.wait_schname_id, -1), isnull(b.wait_objname_id, -1), isnull(b.program_name_id, -1)
           , isnull(b.sqltextid, -1), isnull(b.host_name_id, -1), isnull(b.login_name_id, -1), isnull(b.wait_type_id, -1), isnull(b.qplanid, -1), isnull(b.resource_type_id, -1), isnull(r.request_id, -1)
           , p.gap_s, case when k.known = 1 then b.wait_time_ms else 0 end, case when k.known = 1 then b.elapsed_ms else 0 end
           , isnull(b.req_wait_ms_inc, 0), isnull(b.req_cpu_ms_inc, 0), isnull(b.req_logical_reads_inc, 0), isnull(b.req_phys_reads_inc, 0), isnull(b.req_writes_inc, 0)
           , case when b.stmt_wait_ms_inc is null then 0 else 1 end, isnull(b.stmt_wait_ms_inc, 0)
           , case when t.cpu is null then 0 else 1 end, isnull(t.cpu, 0), isnull(t.lr, 0), isnull(t.pr, 0), isnull(t.wr, 0), isnull(b.child_wait_ms_inc, 0), isnull(b.child_wait_ms, 0)
      from   SqlBLT.session_base b
      join   #polls p on p.poll = b.[now]
      left join #r r on r.session_id = b.session_id and (r.last_req_start_time = b.last_req_start_time or (r.last_req_start_time is null and b.last_req_start_time is null))
      cross apply (select known = case when b.req_cpu_ms >= 0 and b.req_logical_reads >= 0 and b.req_phys_reads >= 0 and b.req_writes >= 0 and b.elapsed_ms >= 0 and b.wait_time_ms >= 0 then 1 else 0 end) k
      cross apply (select req = case when @StatementFirstSampleNull = 0 and b.stmt_cpu_ms_inc is null then 1 else 0 end) f
      cross apply (select cpu = case when f.req = 1 then b.req_cpu_ms_inc else b.stmt_cpu_ms_inc end, lr = case when f.req = 1 then b.req_logical_reads_inc else b.stmt_logical_reads_inc end
                        , pr = case when f.req = 1 then b.req_phys_reads_inc else b.stmt_phys_reads_inc end, wr = case when f.req = 1 then b.req_writes_inc else b.stmt_writes_inc end) t
      where  b.[now] >= @from and b.[now] <= @to
      option (keepfixed plan);
      set @rows = @@rowcount;
      set @t1 = sysdatetime();
      /* the groups of the rows: every enabled set, at every grain the set is stored at, keyed by the set's dimensions; per poll first
         (for the per-poll maxima), then per agg_time */
      insert #g (grain, agg_time, set_id, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id, samples, polls_present, sessions_max, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, physical_reads, writes, stmt_wait_ms, stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads, stmt_writes, child_wait_ms, child_wait_ms_max)
      select x.grain, x.agg_time, x.set_id, x.blt, x.database_id, x.wait_dbname_id, x.wait_schname_id, x.wait_objname_id, x.program_name_id, x.sqltextid, x.host_name_id, x.login_name_id, x.wait_type_id, x.qplanid, x.resource_type_id, x.request_id
           , sum(x.n), count(*), max(x.n), sum(x.ss), sum(x.wm), max(x.wmax), max(x.emax), sum(x.cpu), sum(x.lr), sum(x.pr), sum(x.wr)
           , case when sum(x.nsw) > 0 then sum(x.swm) end, case when sum(x.ns) > 0 then sum(x.scpu) end, case when sum(x.ns) > 0 then sum(x.slr) end
           , case when sum(x.ns) > 0 then sum(x.spr) end, case when sum(x.ns) > 0 then sum(x.swr) end, sum(x.cw), max(x.cwm)
      from   (
              select d.grain, d.agg_time, d.set_id, d.poll, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id
                   , n = count(*), ss = sum(d.gap_s), wm = sum(d.wait_ms), wmax = max(d.wait_max), emax = max(d.elapsed_max)
                   , cpu = sum(d.cpu_ms), lr = sum(d.logical_reads), pr = sum(d.physical_reads), wr = sum(d.writes)
                   , nsw = sum(d.has_stmt_wait), swm = sum(d.stmt_wait_ms), ns = sum(d.has_stmt)
                   , scpu = sum(d.stmt_cpu_ms), slr = sum(d.stmt_logical_reads), spr = sum(d.stmt_physical_reads), swr = sum(d.stmt_writes), cw = sum(d.child_wait_ms), cwm = max(d.child_wait_max)
              from   (
                      select g.grain, g.agg_time, s.set_id, w.poll
                           , blt = case when s.has_blt = 1 then w.blt else '-' end
                           , database_id = case when s.has_database = 1 then w.conn_db_id else -1 end
                           , wait_dbname_id = case when s.has_object = 1 then w.wait_dbname_id else -1 end
                           , wait_schname_id = case when s.has_object = 1 then w.wait_schname_id else -1 end
                           , wait_objname_id = case when s.has_object = 1 then w.wait_objname_id else -1 end
                           , program_name_id = case when s.has_application = 1 then w.program_name_id else -1 end
                           , sqltextid = case when s.has_query = 1 then w.sqltextid else -1 end
                           , host_name_id = case when s.has_host = 1 then w.host_name_id else -1 end
                           , login_name_id = case when s.has_login = 1 then w.login_name_id else -1 end
                           , wait_type_id = case when s.has_wait_type = 1 then w.wait_type_id else -1 end
                           , qplanid = case when s.has_plan = 1 then w.qplanid else -1 end
                           , resource_type_id = case when s.has_resource_type = 1 then w.resource_type_id else -1 end
                           , request_id = case when s.has_request = 1 then w.request_id else -1 end
                           , w.gap_s, w.wait_max, w.elapsed_max, w.wait_ms, w.cpu_ms, w.logical_reads, w.physical_reads, w.writes
                           , w.has_stmt_wait, w.stmt_wait_ms, w.has_stmt, w.stmt_cpu_ms, w.stmt_logical_reads, w.stmt_physical_reads, w.stmt_writes, w.child_wait_ms, w.child_wait_max
                      from   #w w
                      join   SqlBLT.agg_set s on s.enabled = 1
                      cross apply (select grain = 1, agg_time = dateadd(second, datediff(second, '20000101', w.poll), '20000101'), stored = s.at_second
                                   union all select 2, dateadd(minute, datediff(minute, 0, w.poll), 0), s.at_minute
                                   union all select 3, dateadd(hour, datediff(hour, 0, w.poll), 0), s.at_hour
                                   union all select 4, convert(datetime, convert(date, w.poll)), s.at_day) g
                      where  g.stored = 1
                     ) d
              group by d.grain, d.agg_time, d.set_id, d.poll, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id
             ) x
      group by x.grain, x.agg_time, x.set_id, x.blt, x.database_id, x.wait_dbname_id, x.wait_schname_id, x.wait_objname_id, x.program_name_id, x.sqltextid, x.host_name_id, x.login_name_id, x.wait_type_id, x.qplanid, x.resource_type_id, x.request_id
      option (keepfixed plan);
      set @t2 = sysdatetime();
      /* the aggregate tables: existing rows updated, the rest inserted. An update takes one partition, that of the batch's first
         bucket at the grain, then that of its first bucket in a later partition, until none is left */
      set @n1 = 0;
      select @pt = min(agg_time) from #g where grain = 1 option (keepfixed plan);
      while @pt is not null
      begin
         update a
         set    a.samples += g.samples, a.polls_present += g.polls_present, a.session_seconds += g.session_seconds, a.wait_ms += g.wait_ms
              , a.cpu_ms += g.cpu_ms, a.logical_reads += g.logical_reads, a.physical_reads += g.physical_reads, a.writes += g.writes
              , a.sessions_max = case when g.sessions_max > a.sessions_max then g.sessions_max else a.sessions_max end
              , a.wait_ms_max = case when g.wait_ms_max > a.wait_ms_max then g.wait_ms_max else a.wait_ms_max end
              , a.elapsed_ms_max = case when g.elapsed_ms_max > a.elapsed_ms_max then g.elapsed_ms_max else a.elapsed_ms_max end
              , a.stmt_wait_ms = case when g.stmt_wait_ms is null then a.stmt_wait_ms else isnull(a.stmt_wait_ms, 0) + g.stmt_wait_ms end
              , a.stmt_cpu_ms = case when g.stmt_cpu_ms is null then a.stmt_cpu_ms else isnull(a.stmt_cpu_ms, 0) + g.stmt_cpu_ms end
              , a.stmt_logical_reads = case when g.stmt_logical_reads is null then a.stmt_logical_reads else isnull(a.stmt_logical_reads, 0) + g.stmt_logical_reads end
              , a.stmt_physical_reads = case when g.stmt_physical_reads is null then a.stmt_physical_reads else isnull(a.stmt_physical_reads, 0) + g.stmt_physical_reads end
              , a.stmt_writes = case when g.stmt_writes is null then a.stmt_writes else isnull(a.stmt_writes, 0) + g.stmt_writes end
              , a.child_wait_ms += g.child_wait_ms, a.child_wait_ms_max = case when g.child_wait_ms_max > a.child_wait_ms_max then g.child_wait_ms_max else a.child_wait_ms_max end
         from   #g g
         join   SqlBLT.agg_second a with (forceseek) on a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id
         where  g.grain = 1 and $partition.pfSqlBLTSecond(a.agg_time) = $partition.pfSqlBLTSecond(@pt)
         option (keepfixed plan);
         set @n1 += @@rowcount;
         select @pt = min(agg_time) from #g where grain = 1 and $partition.pfSqlBLTSecond(agg_time) > $partition.pfSqlBLTSecond(@pt) option (keepfixed plan);
      end
      insert SqlBLT.agg_second (agg_time, set_id, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id, samples, polls_present, sessions_max, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, physical_reads, writes, stmt_wait_ms, stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads, stmt_writes, child_wait_ms, child_wait_ms_max)
      output 7, inserted.database_id, inserted.wait_dbname_id, inserted.wait_schname_id, inserted.wait_objname_id, inserted.program_name_id, inserted.sqltextid, inserted.host_name_id, inserted.login_name_id, inserted.wait_type_id, inserted.qplanid, inserted.resource_type_id into #n (objid, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id)
      select g.agg_time, g.set_id, g.blt, g.database_id, g.wait_dbname_id, g.wait_schname_id, g.wait_objname_id, g.program_name_id, g.sqltextid, g.host_name_id, g.login_name_id, g.wait_type_id, g.qplanid, g.resource_type_id, g.request_id, g.samples, g.polls_present, g.sessions_max, g.session_seconds, g.wait_ms, g.wait_ms_max, g.elapsed_ms_max, g.cpu_ms, g.logical_reads, g.physical_reads, g.writes, g.stmt_wait_ms, g.stmt_cpu_ms, g.stmt_logical_reads, g.stmt_physical_reads, g.stmt_writes, g.child_wait_ms, g.child_wait_ms_max
      from   #g g
      where  g.grain = 1 and not exists (select 1 from SqlBLT.agg_second a with (forceseek) where a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id)
      option (keepfixed plan);
      set @n1 += @@rowcount;
      set @n2 = 0;
      select @pt = min(agg_time) from #g where grain = 2 option (keepfixed plan);
      while @pt is not null
      begin
         update a
         set    a.samples += g.samples, a.polls_present += g.polls_present, a.session_seconds += g.session_seconds, a.wait_ms += g.wait_ms
              , a.cpu_ms += g.cpu_ms, a.logical_reads += g.logical_reads, a.physical_reads += g.physical_reads, a.writes += g.writes
              , a.sessions_max = case when g.sessions_max > a.sessions_max then g.sessions_max else a.sessions_max end
              , a.wait_ms_max = case when g.wait_ms_max > a.wait_ms_max then g.wait_ms_max else a.wait_ms_max end
              , a.elapsed_ms_max = case when g.elapsed_ms_max > a.elapsed_ms_max then g.elapsed_ms_max else a.elapsed_ms_max end
              , a.stmt_wait_ms = case when g.stmt_wait_ms is null then a.stmt_wait_ms else isnull(a.stmt_wait_ms, 0) + g.stmt_wait_ms end
              , a.stmt_cpu_ms = case when g.stmt_cpu_ms is null then a.stmt_cpu_ms else isnull(a.stmt_cpu_ms, 0) + g.stmt_cpu_ms end
              , a.stmt_logical_reads = case when g.stmt_logical_reads is null then a.stmt_logical_reads else isnull(a.stmt_logical_reads, 0) + g.stmt_logical_reads end
              , a.stmt_physical_reads = case when g.stmt_physical_reads is null then a.stmt_physical_reads else isnull(a.stmt_physical_reads, 0) + g.stmt_physical_reads end
              , a.stmt_writes = case when g.stmt_writes is null then a.stmt_writes else isnull(a.stmt_writes, 0) + g.stmt_writes end
              , a.child_wait_ms += g.child_wait_ms, a.child_wait_ms_max = case when g.child_wait_ms_max > a.child_wait_ms_max then g.child_wait_ms_max else a.child_wait_ms_max end
         from   #g g
         join   SqlBLT.agg_minute a with (forceseek) on a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id
         where  g.grain = 2 and $partition.pfSqlBLTMinute(a.agg_time) = $partition.pfSqlBLTMinute(@pt)
         option (keepfixed plan);
         set @n2 += @@rowcount;
         select @pt = min(agg_time) from #g where grain = 2 and $partition.pfSqlBLTMinute(agg_time) > $partition.pfSqlBLTMinute(@pt) option (keepfixed plan);
      end
      insert SqlBLT.agg_minute (agg_time, set_id, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id, samples, polls_present, sessions_max, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, physical_reads, writes, stmt_wait_ms, stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads, stmt_writes, child_wait_ms, child_wait_ms_max)
      output 8, inserted.database_id, inserted.wait_dbname_id, inserted.wait_schname_id, inserted.wait_objname_id, inserted.program_name_id, inserted.sqltextid, inserted.host_name_id, inserted.login_name_id, inserted.wait_type_id, inserted.qplanid, inserted.resource_type_id into #n (objid, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id)
      select g.agg_time, g.set_id, g.blt, g.database_id, g.wait_dbname_id, g.wait_schname_id, g.wait_objname_id, g.program_name_id, g.sqltextid, g.host_name_id, g.login_name_id, g.wait_type_id, g.qplanid, g.resource_type_id, g.request_id, g.samples, g.polls_present, g.sessions_max, g.session_seconds, g.wait_ms, g.wait_ms_max, g.elapsed_ms_max, g.cpu_ms, g.logical_reads, g.physical_reads, g.writes, g.stmt_wait_ms, g.stmt_cpu_ms, g.stmt_logical_reads, g.stmt_physical_reads, g.stmt_writes, g.child_wait_ms, g.child_wait_ms_max
      from   #g g
      where  g.grain = 2 and not exists (select 1 from SqlBLT.agg_minute a with (forceseek) where a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id)
      option (keepfixed plan);
      set @n2 += @@rowcount;
      set @n3 = 0;
      select @pt = min(agg_time) from #g where grain = 3 option (keepfixed plan);
      while @pt is not null
      begin
         update a
         set    a.samples += g.samples, a.polls_present += g.polls_present, a.session_seconds += g.session_seconds, a.wait_ms += g.wait_ms
              , a.cpu_ms += g.cpu_ms, a.logical_reads += g.logical_reads, a.physical_reads += g.physical_reads, a.writes += g.writes
              , a.sessions_max = case when g.sessions_max > a.sessions_max then g.sessions_max else a.sessions_max end
              , a.wait_ms_max = case when g.wait_ms_max > a.wait_ms_max then g.wait_ms_max else a.wait_ms_max end
              , a.elapsed_ms_max = case when g.elapsed_ms_max > a.elapsed_ms_max then g.elapsed_ms_max else a.elapsed_ms_max end
              , a.stmt_wait_ms = case when g.stmt_wait_ms is null then a.stmt_wait_ms else isnull(a.stmt_wait_ms, 0) + g.stmt_wait_ms end
              , a.stmt_cpu_ms = case when g.stmt_cpu_ms is null then a.stmt_cpu_ms else isnull(a.stmt_cpu_ms, 0) + g.stmt_cpu_ms end
              , a.stmt_logical_reads = case when g.stmt_logical_reads is null then a.stmt_logical_reads else isnull(a.stmt_logical_reads, 0) + g.stmt_logical_reads end
              , a.stmt_physical_reads = case when g.stmt_physical_reads is null then a.stmt_physical_reads else isnull(a.stmt_physical_reads, 0) + g.stmt_physical_reads end
              , a.stmt_writes = case when g.stmt_writes is null then a.stmt_writes else isnull(a.stmt_writes, 0) + g.stmt_writes end
              , a.child_wait_ms += g.child_wait_ms, a.child_wait_ms_max = case when g.child_wait_ms_max > a.child_wait_ms_max then g.child_wait_ms_max else a.child_wait_ms_max end
         from   #g g
         join   SqlBLT.agg_hour a with (forceseek) on a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id
         where  g.grain = 3 and $partition.pfSqlBLTHour(a.agg_time) = $partition.pfSqlBLTHour(@pt)
         option (keepfixed plan);
         set @n3 += @@rowcount;
         select @pt = min(agg_time) from #g where grain = 3 and $partition.pfSqlBLTHour(agg_time) > $partition.pfSqlBLTHour(@pt) option (keepfixed plan);
      end
      insert SqlBLT.agg_hour (agg_time, set_id, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id, samples, polls_present, sessions_max, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, physical_reads, writes, stmt_wait_ms, stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads, stmt_writes, child_wait_ms, child_wait_ms_max)
      output 9, inserted.database_id, inserted.wait_dbname_id, inserted.wait_schname_id, inserted.wait_objname_id, inserted.program_name_id, inserted.sqltextid, inserted.host_name_id, inserted.login_name_id, inserted.wait_type_id, inserted.qplanid, inserted.resource_type_id into #n (objid, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id)
      select g.agg_time, g.set_id, g.blt, g.database_id, g.wait_dbname_id, g.wait_schname_id, g.wait_objname_id, g.program_name_id, g.sqltextid, g.host_name_id, g.login_name_id, g.wait_type_id, g.qplanid, g.resource_type_id, g.request_id, g.samples, g.polls_present, g.sessions_max, g.session_seconds, g.wait_ms, g.wait_ms_max, g.elapsed_ms_max, g.cpu_ms, g.logical_reads, g.physical_reads, g.writes, g.stmt_wait_ms, g.stmt_cpu_ms, g.stmt_logical_reads, g.stmt_physical_reads, g.stmt_writes, g.child_wait_ms, g.child_wait_ms_max
      from   #g g
      where  g.grain = 3 and not exists (select 1 from SqlBLT.agg_hour a with (forceseek) where a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id)
      option (keepfixed plan);
      set @n3 += @@rowcount;
      set @n4 = 0;
      select @pt = min(agg_time) from #g where grain = 4 option (keepfixed plan);
      while @pt is not null
      begin
         update a
         set    a.samples += g.samples, a.polls_present += g.polls_present, a.session_seconds += g.session_seconds, a.wait_ms += g.wait_ms
              , a.cpu_ms += g.cpu_ms, a.logical_reads += g.logical_reads, a.physical_reads += g.physical_reads, a.writes += g.writes
              , a.sessions_max = case when g.sessions_max > a.sessions_max then g.sessions_max else a.sessions_max end
              , a.wait_ms_max = case when g.wait_ms_max > a.wait_ms_max then g.wait_ms_max else a.wait_ms_max end
              , a.elapsed_ms_max = case when g.elapsed_ms_max > a.elapsed_ms_max then g.elapsed_ms_max else a.elapsed_ms_max end
              , a.stmt_wait_ms = case when g.stmt_wait_ms is null then a.stmt_wait_ms else isnull(a.stmt_wait_ms, 0) + g.stmt_wait_ms end
              , a.stmt_cpu_ms = case when g.stmt_cpu_ms is null then a.stmt_cpu_ms else isnull(a.stmt_cpu_ms, 0) + g.stmt_cpu_ms end
              , a.stmt_logical_reads = case when g.stmt_logical_reads is null then a.stmt_logical_reads else isnull(a.stmt_logical_reads, 0) + g.stmt_logical_reads end
              , a.stmt_physical_reads = case when g.stmt_physical_reads is null then a.stmt_physical_reads else isnull(a.stmt_physical_reads, 0) + g.stmt_physical_reads end
              , a.stmt_writes = case when g.stmt_writes is null then a.stmt_writes else isnull(a.stmt_writes, 0) + g.stmt_writes end
              , a.child_wait_ms += g.child_wait_ms, a.child_wait_ms_max = case when g.child_wait_ms_max > a.child_wait_ms_max then g.child_wait_ms_max else a.child_wait_ms_max end
         from   #g g
         join   SqlBLT.agg_day a with (forceseek) on a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id
         where  g.grain = 4 and $partition.pfSqlBLTDay(a.agg_time) = $partition.pfSqlBLTDay(@pt)
         option (keepfixed plan);
         set @n4 += @@rowcount;
         select @pt = min(agg_time) from #g where grain = 4 and $partition.pfSqlBLTDay(agg_time) > $partition.pfSqlBLTDay(@pt) option (keepfixed plan);
      end
      insert SqlBLT.agg_day (agg_time, set_id, blt, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id, request_id, samples, polls_present, sessions_max, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, physical_reads, writes, stmt_wait_ms, stmt_cpu_ms, stmt_logical_reads, stmt_physical_reads, stmt_writes, child_wait_ms, child_wait_ms_max)
      output 10, inserted.database_id, inserted.wait_dbname_id, inserted.wait_schname_id, inserted.wait_objname_id, inserted.program_name_id, inserted.sqltextid, inserted.host_name_id, inserted.login_name_id, inserted.wait_type_id, inserted.qplanid, inserted.resource_type_id into #n (objid, database_id, wait_dbname_id, wait_schname_id, wait_objname_id, program_name_id, sqltextid, host_name_id, login_name_id, wait_type_id, qplanid, resource_type_id)
      select g.agg_time, g.set_id, g.blt, g.database_id, g.wait_dbname_id, g.wait_schname_id, g.wait_objname_id, g.program_name_id, g.sqltextid, g.host_name_id, g.login_name_id, g.wait_type_id, g.qplanid, g.resource_type_id, g.request_id, g.samples, g.polls_present, g.sessions_max, g.session_seconds, g.wait_ms, g.wait_ms_max, g.elapsed_ms_max, g.cpu_ms, g.logical_reads, g.physical_reads, g.writes, g.stmt_wait_ms, g.stmt_cpu_ms, g.stmt_logical_reads, g.stmt_physical_reads, g.stmt_writes, g.child_wait_ms, g.child_wait_ms_max
      from   #g g
      where  g.grain = 4 and not exists (select 1 from SqlBLT.agg_day a with (forceseek) where a.agg_time = g.agg_time and a.set_id = g.set_id and a.blt = g.blt and a.database_id = g.database_id and a.wait_dbname_id = g.wait_dbname_id and a.wait_schname_id = g.wait_schname_id and a.wait_objname_id = g.wait_objname_id and a.program_name_id = g.program_name_id and a.sqltextid = g.sqltextid and a.host_name_id = g.host_name_id and a.login_name_id = g.login_name_id and a.wait_type_id = g.wait_type_id and a.qplanid = g.qplanid and a.resource_type_id = g.resource_type_id and a.request_id = g.request_id)
      option (keepfixed plan);
      set @n4 += @@rowcount;
      /* the reference counts of the rows inserted (SqlBLT.ref_counts: objid 7 to 10 = agg_second, agg_minute, agg_hour, agg_day;
         ref_objid 16 = ref_value, 1 = ref_sqltext, 3 = ref_qplan); the key -1 of a dimension the set lacks is no reference */
      insert #c (objid, ref_objid, ref_id, n)
      select n.objid, v.ref_objid, v.ref_id, count(*)
      from   #n n
      cross apply (values (16, n.database_id), (16, n.wait_dbname_id), (16, n.wait_schname_id), (16, n.wait_objname_id), (16, n.program_name_id), (16, n.host_name_id)
                        , (16, n.login_name_id), (16, n.wait_type_id), (16, n.resource_type_id), (1, n.sqltextid), (3, n.qplanid)) v (ref_objid, ref_id)
      where  v.ref_id > 0
      group by n.objid, v.ref_objid, v.ref_id
      option (keepfixed plan);
      insert SqlBLT.ref_counts (objid, ref_objid, ref_id, ref_count)
      select c.objid, c.ref_objid, c.ref_id, 0 from #c c
      where  not exists (select 1 from SqlBLT.ref_counts x with (updlock, holdlock, forceseek) where x.objid = c.objid and x.ref_objid = c.ref_objid and x.ref_id = c.ref_id)
      option (keepfixed plan);
      update x set x.ref_count += c.n from #c c join SqlBLT.ref_counts x with (forceseek) on x.objid = c.objid and x.ref_objid = c.ref_objid and x.ref_id = c.ref_id option (keepfixed plan);
      update a
      set    ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'completed', rows_read = @rows, rows_second = @n1, rows_minute = @n2, rows_hour = @n3, rows_day = @n4
           , ms_read = datediff(millisecond, @t0, @t1), ms_group = datediff(millisecond, @t1, @t2), ms_write = datediff(millisecond, @t2, sysdatetime())
      from   SqlBLT.log_aggregate a cross apply (select t = getdate()) e
      where  a.aggregate_id = @aggregate_id;
      commit transaction;
   end try
   begin catch
      if @@trancount > 0 rollback transaction;
      set @msg = N'error ' + convert(nvarchar(10), error_number()) + N' in batch ' + convert(nvarchar(10), @aggregate_id) + N': ' + error_message();
      update a set ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'failed', error_message = @msg from SqlBLT.log_aggregate a cross apply (select t = getdate()) e where a.aggregate_id = @aggregate_id;
      exec sp_releaseapplock @Resource = N'SqlBLT.Aggregate', @LockOwner = N'Session';
      raiserror('SqlBLT.Aggregate: %s', 16, 1, @msg);
      return;
   end catch
end
exec sp_releaseapplock @Resource = N'SqlBLT.Aggregate', @LockOwner = N'Session';
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.Aggregate';
/*[[ SqlBLT.CollectMetrics ]]
/* SqlBLT.CollectMetrics
   Samples the instance at every run (the SqlBLT_Metrics job, every 10 seconds) for the metrics SqlBLT.metric enables: wait time by wait
   type group (sys.dm_os_wait_stats, the benign types of SqlBLT.metric_wait_skip left out of the totals), performance counters
   (sys.dm_os_performance_counters: a per-second or cumulative counter as its growth, a ratio over its base, an average as the growth of
   its value over the growth of its base), CPU from the scheduler monitor ring buffer (sys.dm_db_resource_stats on Azure SQL Database),
   the schedulers, memory grants and process memory, user sessions and requests, tempdb space and file IO per database
   (sys.dm_io_virtual_file_stats, data files and the log apart). A gauge (kind G) is stored as sampled; a cumulative value (D) as its
   growth since the previous run, an average (A) as the growth of its value over the growth of its base; the previous run's cumulative
   values are kept in SqlBLT.metric_state, emptied so that the next run stores no deltas when the instance has restarted
   (sys.dm_os_sys_info.sqlserver_start_time) or the previous run is older than @MaxIntervalSeconds; a cumulative value that went
   backwards stores nothing. The rows go to SqlBLT.metric_base with the run time and, for D and A, the interval in seconds; one row per
   run to SqlBLT.log_metrics; a failure to SqlBLT.log_metrics_error and is raised. A parameter that is not passed takes its value
   from SqlBLT.config_setting (procedure_name CollectMetrics), read at every execution. */
create procedure SqlBLT.CollectMetrics
   @MaxIntervalSeconds        int = null   /* a previous run older than this gives no deltas: the state is rebuilt */
 , @SkipIdleDatabaseIO        bit = null   /* 1 = a per-database file IO row with no activity in the interval (a zero delta) is not stored; the aggregates' rates divide by the bucket's seconds, so a missing row counts as zero */
as
begin
set nocount on;
declare @now datetime = getdate(), @t0 datetime2 = sysdatetime(), @t1 datetime2, @t2 datetime2, @t3 datetime2, @t4 datetime2, @version char(13) = (select top (1) version from SqlBLT.config_version order by installed desc, version desc)
      , @edition int = convert(int, serverproperty('EngineEdition')), @prev datetime, @seconds int, @start float, @start_prev float
      , @rows int = 0, @nw int = 0, @nc int = 0, @nf int = 0, @msg nvarchar(2048);
/* the settings: a parameter that is not passed takes its value from SqlBLT.config_setting */
select @MaxIntervalSeconds = isnull(@MaxIntervalSeconds, (select value from SqlBLT.config_setting where procedure_name = N'CollectMetrics' and setting_name = N'MaxIntervalSeconds'))
     , @SkipIdleDatabaseIO = isnull(@SkipIdleDatabaseIO, (select value from SqlBLT.config_setting where procedure_name = N'CollectMetrics' and setting_name = N'SkipIdleDatabaseIO'));
if isnull(@MaxIntervalSeconds, 0) < 1 or @SkipIdleDatabaseIO is null
begin
   raiserror('SqlBLT.CollectMetrics: @MaxIntervalSeconds takes 1 or more, @SkipIdleDatabaseIO 0 or 1; a parameter that is not passed takes its value from SqlBLT.config_setting, which must hold its row', 16, 1);
   return;
end
begin try
   /* the state: the previous run's cumulative values; a restart of the instance or a gap longer than @MaxIntervalSeconds empties it */
   select @start = convert(float, sqlserver_start_time) from sys.dm_os_sys_info;
   select @prev = sampled, @start_prev = raw from SqlBLT.metric_state where metric_id = 0 and scope_id = 0;
   set @seconds = datediff(second, @prev, @now);
   if @prev is null or @start_prev <> @start or @seconds > @MaxIntervalSeconds or @seconds < 1
   begin
      delete SqlBLT.metric_state;
      set @seconds = null;
   end
   create table #raw (metric_id smallint not null, scope_id int not null, raw float null, raw_base float null, gauge float null, primary key clustered (metric_id, scope_id));
   create table #out (metric_id smallint not null, scope_id int not null, value float not null, seconds int not null, primary key clustered (metric_id, scope_id));
   /* W and X: the wait statistics, read once: each type with whether it is a benign one of SqlBLT.metric_wait_skip; the groups and the
      totals (wait time 23, signal wait time 24) come from the same snapshot, so that "other" (25) never goes negative */
   create table #ws (wait_type nvarchar(60) collate database_default not null primary key, wait_ms float not null, signal_ms float not null, skipped bit not null);
   insert #ws (wait_type, wait_ms, signal_ms, skipped)
   select w.wait_type collate database_default, convert(float, w.wait_time_ms), convert(float, w.signal_wait_time_ms)
        , case when exists (select 1 from SqlBLT.metric_wait_skip s where w.wait_type collate database_default like s.pattern) then 1 else 0 end
   from   sys.dm_os_wait_stats w;
   insert #raw (metric_id, scope_id, raw)
   select m.metric_id, 0, sum(w.wait_ms)
   from   SqlBLT.metric m
   join   #ws w on w.wait_type like m.pattern
   where  m.source = 'W' and m.enabled = 1 and m.pattern is not null and w.skipped = 0
   group by m.metric_id;
   set @nw = @@rowcount;
   insert #raw (metric_id, scope_id, raw)
   select x.metric_id, 0, x.v
   from   (select metric_id = 23, v = sum(wait_ms) from #ws where skipped = 0 union all select 24, sum(signal_ms) from #ws where skipped = 0) x
   where  x.v is not null and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);
   set @t1 = sysdatetime();
   /* C: the counters, read once, for the objects the dictionary names (the object after the SQLServer: or MSSQL$name: prefix): a
      gauge as sampled (a ratio of type 537003008 or 537003264 over its base), a cumulative value and its base for the deltas; a metric
      that names no instance takes every instance of its counter, summed (a ratio per instance, their sum at most 100) */
   create table #pc (obj nvarchar(128) collate database_default not null, counter_name nvarchar(128) collate database_default not null, instance_name nvarchar(128) collate database_default not null, cntr_value bigint not null, cntr_type int not null, primary key clustered (obj, counter_name, instance_name));
   insert #pc (obj, counter_name, instance_name, cntr_value, cntr_type)
   select c.obj, c.counter_name, c.instance_name, max(c.cntr_value), max(c.cntr_type)
   from   (select obj = substring(rtrim(object_name), charindex(N':', object_name) + 1, 128) collate database_default, counter_name = rtrim(counter_name) collate database_default, instance_name = rtrim(instance_name) collate database_default, cntr_value, cntr_type
           from   sys.dm_os_performance_counters) c
   where  exists (select 1 from SqlBLT.metric m where m.source = 'C' and m.enabled = 1 and m.object_name = c.obj)
   group by c.obj, c.counter_name, c.instance_name;
   insert #raw (metric_id, scope_id, raw, raw_base, gauge)
   select m.metric_id, 0
        , case when m.kind in ('D', 'A') then sum(convert(float, c.cntr_value)) end
        , case when m.kind = 'A' and sum(x.no_base) = 0 then sum(convert(float, isnull(b.cntr_value, 0))) end
        , case when m.kind = 'G' and sum(x.has) > 0 then case when max(x.ratio) = 1 and sum(x.g) > 100.0 then 100.0 else sum(x.g) end end
   from   SqlBLT.metric m
   join   #pc c on c.obj = m.object_name and c.counter_name = m.counter_name and (c.instance_name = m.instance_name or m.instance_name is null)
   left join #pc b on m.base_counter is not null and b.obj = c.obj and b.counter_name = m.base_counter and b.instance_name = c.instance_name
   cross apply (select ratio = case when c.cntr_type in (537003008, 537003264) then 1 else 0 end, no_base = case when b.cntr_value is null then 1 else 0 end) t
   cross apply (select v = case when t.ratio = 0 then convert(float, c.cntr_value) when b.cntr_value > 0 then case when c.cntr_value >= b.cntr_value then 100.0 else 100.0 * c.cntr_value / b.cntr_value end end) y
   cross apply (select t.ratio, t.no_base, g = isnull(y.v, 0), has = case when y.v is null then 0 else 1 end) x
   where  m.source = 'C' and m.enabled = 1 and m.object_name is not null and m.counter_name is not null
   group by m.metric_id, m.kind;
   set @nc = @@rowcount;
   set @t2 = sysdatetime();
   /* R: CPU from the latest scheduler monitor record; A: sys.dm_db_resource_stats on Azure SQL Database */
   if @edition <> 5
      insert #raw (metric_id, scope_id, gauge)
      select x.metric_id, 0, x.v
      from   (select top (1) sqlcpu = r.rec.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int')
                          , idle = r.rec.value('(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int')
              from   (select rec = convert(xml, record), [timestamp] from sys.dm_os_ring_buffers where ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR' and record like N'%<SystemHealth>%') r
              order by r.[timestamp] desc) s
      cross apply (values (100, convert(float, s.sqlcpu)), (101, convert(float, 100 - s.sqlcpu - s.idle)), (102, convert(float, s.idle))) x (metric_id, v)
      where  s.sqlcpu is not null and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);
   else
      exec sp_executesql N'insert #raw (metric_id, scope_id, gauge)
      select x.metric_id, 0, x.v
      from   (select top (1) avg_cpu_percent, avg_data_io_percent, avg_log_write_percent, avg_memory_usage_percent, max_worker_percent from sys.dm_db_resource_stats order by end_time desc) s
      cross apply (values (103, convert(float, s.avg_cpu_percent)), (104, convert(float, s.avg_data_io_percent)), (105, convert(float, s.avg_log_write_percent)), (106, convert(float, s.avg_memory_usage_percent)), (107, convert(float, s.max_worker_percent))) x (metric_id, v)
      where  x.v is not null and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);';
   /* S: the schedulers */
   insert #raw (metric_id, scope_id, gauge)
   select x.metric_id, 0, x.v
   from   (select runnable = sum(runnable_tasks_count), pending = sum(pending_disk_io_count), workers = sum(current_workers_count), tasks = sum(current_tasks_count) from sys.dm_os_schedulers where status = N'VISIBLE ONLINE') s
   cross apply (values (110, convert(float, s.runnable)), (111, convert(float, s.pending)), (112, convert(float, s.workers)), (113, convert(float, s.tasks))) x (metric_id, v)
   where  x.v is not null and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);
   /* M: memory grants, and the process memory (not on Azure SQL Database) */
   insert #raw (metric_id, scope_id, gauge)
   select x.metric_id, 0, x.v
   from   (select waiters = sum(waiter_count), grantees = sum(grantee_count), available_mb = sum(available_memory_kb) / 1024.0 from sys.dm_exec_query_resource_semaphores) s
   cross apply (values (120, convert(float, s.waiters)), (121, convert(float, s.grantees)), (122, convert(float, s.available_mb))) x (metric_id, v)
   where  x.v is not null and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);
   if @edition <> 5
      exec sp_executesql N'insert #raw (metric_id, scope_id, gauge)
      select x.metric_id, 0, x.v
      from   (select in_use_mb = physical_memory_in_use_kb / 1024.0, utilization = memory_utilization_percentage from sys.dm_os_process_memory) s
      cross apply (values (123, convert(float, s.in_use_mb)), (124, convert(float, s.utilization))) x (metric_id, v)
      where  x.v is not null and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);';
   /* Q: user sessions and requests */
   insert #raw (metric_id, scope_id, gauge)
   select x.metric_id, 0, x.v
   from   (select sessions = (select count(*) from sys.dm_exec_sessions where is_user_process = 1)
                , active = count(*)
                , blocked = sum(case when r.blocking_session_id <> 0 and r.blocking_session_id <> r.session_id then 1 else 0 end)
                , waiting = sum(case when r.status = N'suspended' then 1 else 0 end)
           from   sys.dm_exec_requests r
           join   sys.dm_exec_sessions s on s.session_id = r.session_id
           where  s.is_user_process = 1 and r.session_id <> @@spid) s
   cross apply (values (130, convert(float, s.sessions)), (131, convert(float, s.active)), (132, convert(float, isnull(s.blocked, 0))), (133, convert(float, isnull(s.waiting, 0)))) x (metric_id, v)
   where  exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);
   /* T: tempdb space (not on Azure SQL Database) */
   if @edition <> 5
      exec sp_executesql N'insert #raw (metric_id, scope_id, gauge)
      select x.metric_id, 0, x.v
      from   (select version_mb = sum(version_store_reserved_page_count) * 8 / 1024.0, user_mb = sum(user_object_reserved_page_count) * 8 / 1024.0, internal_mb = sum(internal_object_reserved_page_count) * 8 / 1024.0, free_mb = sum(unallocated_extent_page_count) * 8 / 1024.0 from tempdb.sys.dm_db_file_space_usage) s
      cross apply (values (140, convert(float, s.version_mb)), (141, convert(float, s.user_mb)), (142, convert(float, s.internal_mb)), (143, convert(float, s.free_mb))) x (metric_id, v)
      where  x.v is not null and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);';
   set @t3 = sysdatetime();
   /* F: file IO per database, the data files and the log apart (Azure SQL Database: the current database) */
   if @edition <> 5
      exec sp_executesql N'insert #raw (metric_id, scope_id, raw)
      select x.metric_id, f.database_id, x.v
      from   (select v.database_id, t = case when mf.type_desc = N''LOG'' then 1 else 0 end
                   , reads = sum(v.num_of_reads), read_mb = sum(v.num_of_bytes_read) / 1048576.0, read_ms = sum(v.io_stall_read_ms)
                   , writes = sum(v.num_of_writes), write_mb = sum(v.num_of_bytes_written) / 1048576.0, write_ms = sum(v.io_stall_write_ms)
              from   sys.dm_io_virtual_file_stats(null, null) v
              join   sys.master_files mf on mf.database_id = v.database_id and mf.file_id = v.file_id
              group by v.database_id, case when mf.type_desc = N''LOG'' then 1 else 0 end) f
      cross apply (values (150, convert(float, f.reads), 0), (151, convert(float, f.read_mb), 0), (152, convert(float, f.read_ms), 0), (153, convert(float, f.writes), 0), (154, convert(float, f.write_mb), 0), (155, convert(float, f.write_ms), 0)
                        , (156, convert(float, f.writes), 1), (157, convert(float, f.write_mb), 1), (158, convert(float, f.write_ms), 1), (159, convert(float, f.reads), 1), (160, convert(float, f.read_ms), 1)) x (metric_id, v, t)
      where  x.t = f.t and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);';
   else
      exec sp_executesql N'insert #raw (metric_id, scope_id, raw)
      select x.metric_id, db_id(), x.v
      from   (select t = case when df.type_desc = N''LOG'' then 1 else 0 end
                   , reads = sum(v.num_of_reads), read_mb = sum(v.num_of_bytes_read) / 1048576.0, read_ms = sum(v.io_stall_read_ms)
                   , writes = sum(v.num_of_writes), write_mb = sum(v.num_of_bytes_written) / 1048576.0, write_ms = sum(v.io_stall_write_ms)
              from   sys.dm_io_virtual_file_stats(db_id(), null) v
              join   sys.database_files df on df.file_id = v.file_id
              group by case when df.type_desc = N''LOG'' then 1 else 0 end) f
      cross apply (values (150, convert(float, f.reads), 0), (151, convert(float, f.read_mb), 0), (152, convert(float, f.read_ms), 0), (153, convert(float, f.writes), 0), (154, convert(float, f.write_mb), 0), (155, convert(float, f.write_ms), 0)
                        , (156, convert(float, f.writes), 1), (157, convert(float, f.write_mb), 1), (158, convert(float, f.write_ms), 1), (159, convert(float, f.reads), 1), (160, convert(float, f.read_ms), 1)) x (metric_id, v, t)
      where  x.t = f.t and exists (select 1 from SqlBLT.metric m where m.metric_id = x.metric_id and m.enabled = 1);';
   select @nf = count(*) from #raw where metric_id between 150 and 160;
   /* the scopes: the databases' names, kept so that a restored copy still names them (a name change or an hour since the last
      sighting renews a row; new databases are added) */
   if @edition <> 5
      exec sp_executesql N'update s set s.name = d.name, s.last_seen = @now from SqlBLT.metric_scope s join sys.databases d on d.database_id = s.scope_id where s.name <> d.name collate database_default or s.last_seen < dateadd(hour, -1, @now);
      insert SqlBLT.metric_scope (scope_id, name, first_seen, last_seen) select d.database_id, d.name, @now, @now from sys.databases d where not exists (select 1 from SqlBLT.metric_scope s where s.scope_id = d.database_id);', N'@now datetime', @now = @now;
   else
   begin
      update SqlBLT.metric_scope set name = db_name(), last_seen = @now where scope_id = db_id() and (name <> db_name() collate database_default or last_seen < dateadd(hour, -1, @now));
      if not exists (select 1 from SqlBLT.metric_scope where scope_id = db_id()) insert SqlBLT.metric_scope (scope_id, name, first_seen, last_seen) values (db_id(), db_name(), @now, @now);
   end
   set @t4 = sysdatetime();
   /* the rows: gauges as sampled; deltas and averages against the state, where it holds the previous value and nothing went backwards */
   insert #out (metric_id, scope_id, value, seconds)
   select r.metric_id, r.scope_id, r.gauge, 0
   from   #raw r
   join   SqlBLT.metric m on m.metric_id = r.metric_id
   where  m.kind = 'G' and r.gauge is not null;
   if @seconds is not null
      insert #out (metric_id, scope_id, value, seconds)
      select r.metric_id, r.scope_id
           , case m.kind when 'D' then r.raw - s.raw else (r.raw - s.raw) / (r.raw_base - s.raw_base) end, @seconds
      from   #raw r
      join   SqlBLT.metric m on m.metric_id = r.metric_id
      join   SqlBLT.metric_state s on s.metric_id = r.metric_id and s.scope_id = r.scope_id
      where  m.kind in ('D', 'A') and r.raw is not null and s.raw is not null and r.raw >= s.raw
        and  (m.kind = 'D' or (r.raw_base is not null and s.raw_base is not null and r.raw_base > s.raw_base))
      option (keepfixed plan);   /* SqlBLT.metric_state is rewritten every run; without this the statement recompiles whenever its statistics are updated */
   /* the per-database file IO rows of an idle interval (a zero delta) are not stored */
   if @SkipIdleDatabaseIO = 1
      delete o from #out o join SqlBLT.metric m on m.metric_id = o.metric_id where m.per_database = 1 and o.value = 0;
   select @nf = count(*) from #out o join SqlBLT.metric m on m.metric_id = o.metric_id where m.per_database = 1;   /* the per-database rows stored */
   /* X: the other waits: the total less the tracked groups */
   if exists (select 1 from #out where metric_id = 23) and exists (select 1 from SqlBLT.metric where metric_id = 25 and enabled = 1)
      insert #out (metric_id, scope_id, value, seconds)
      select 25, 0, (select value from #out where metric_id = 23) - isnull((select sum(o.value) from #out o join SqlBLT.metric m on m.metric_id = o.metric_id where m.source = 'W'), 0), @seconds;
   insert SqlBLT.metric_base ([now], metric_id, scope_id, value, seconds)
   select @now, metric_id, scope_id, value, seconds from #out;
   set @rows = @@rowcount;
   /* the state: this run's cumulative values, the run time and the instance start */
   delete SqlBLT.metric_state;
   insert SqlBLT.metric_state (metric_id, scope_id, sampled, raw, raw_base)
   select metric_id, scope_id, @now, raw, raw_base from #raw where raw is not null
   union all
   select 0, 0, @now, @start, null;
   insert SqlBLT.log_metrics ([now], version, rows_written, seconds, duration_ms, waits, counters, io_rows, ms_waits, ms_counters, ms_other, ms_io, ms_store)
   values (@now, @version, @rows, @seconds, datediff(millisecond, @t0, sysdatetime()), @nw, @nc, @nf
         , datediff(millisecond, @t0, @t1), datediff(millisecond, @t1, @t2), datediff(millisecond, @t2, @t3), datediff(millisecond, @t3, @t4), datediff(millisecond, @t4, sysdatetime()));
end try
begin catch
   set @msg = N'error ' + convert(nvarchar(10), error_number()) + N': ' + error_message();
   if not exists (select 1 from SqlBLT.log_metrics_error where [now] = @now)
      insert into SqlBLT.log_metrics_error ([now], error_number, error_message)
      values (@now, error_number(), @msg);
   raiserror('SqlBLT.CollectMetrics: %s', 16, 1, @msg);
   return;
end catch
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.CollectMetrics';
/*[[ SqlBLT.AggregateMetrics ]]
/* SqlBLT.AggregateMetrics
   Computes SqlBLT.metric_minute, metric_hour and metric_day from SqlBLT.metric_base in batches of runs, continuing from the last
   completed batch recorded in SqlBLT.log_metrics_aggregate: a batch takes the next @MaxPollsPerBatch runs of SqlBLT.log_metrics, reads
   their rows and adds them to each grain's row of the metric and scope: samples and seconds summed, value_sum summed, value_min and
   value_max compared, value_last the value of the latest run. A D or A metric's rate at a grain is value_sum / seconds, a gauge's
   average value_sum / samples. One execution runs up to @MaxBatches batches and stops when no runs remain; one execution runs at a
   time (application lock SqlBLT.AggregateMetrics). A batch is one transaction; a failure is logged, raised, and repeated next time.
   A row's seconds are the intervals of every run of its minute, hour or day, whether or not the metric has a row in each run:
   SqlBLT.CollectMetrics stores no row for a database without file IO in an interval (@SkipIdleDatabaseIO), and the rate of such a
   database still divides by the whole period. A batch adds its seconds to every row of the hours and days it covers, and a row
   inserted takes the seconds of the runs of its period so far.
   A batch is staged in temporary tables or, with @InMemoryWorkTables = 1, in the memory-optimized tables SqlBLT.metric_agg_polls (the
   batch's runs, each with its three buckets and the run's interval) and SqlBLT.metric_agg_rows (the aggregated rows): schema only,
   emptied by the next batch, no tempdb; their statements recompile per batch. The procedure creates the two tables when they are
   missing, which needs a MEMORY_OPTIMIZED_DATA filegroup in the database. Either way the statements seek the aggregate tables by
   their key (metric, scope, time), and an update names the partition it writes beside that seek ($PARTITION.<function>(agg_time) =
   $PARTITION.<function>(a bucket of the batch)), one partition at a time: a batch whose buckets lie in two partitions updates the
   first, then the second.
   Once a memory-optimized table has existed in a database, SQL Server no longer truncates that database's log at automatic
   checkpoints, whether the table is kept or dropped. Such a database holds In-Memory OLTP checkpoint files, and for it an execution
   ends with two checkpoints, which truncate the log; they are issued when the caller is a sysadmin or a member of db_owner.
   A parameter that is not passed takes its value from SqlBLT.config_setting (procedure_name AggregateMetrics), read at every
   execution. */
create procedure SqlBLT.AggregateMetrics
   @MaxPollsPerBatch          int      = null  /* runs per batch */
 , @MaxBatches                int      = null  /* batches per execution */
 , @InMemoryWorkTables        bit      = null  /* where a batch is staged: 1 = the memory-optimized tables SqlBLT.metric_agg_polls and SqlBLT.metric_agg_rows, created when missing; 0 = temporary tables */
as
begin
set nocount on;
/* the settings: a parameter that is not passed takes its value from SqlBLT.config_setting */
select @MaxPollsPerBatch = isnull(@MaxPollsPerBatch, (select value from SqlBLT.config_setting where procedure_name = N'AggregateMetrics' and setting_name = N'MaxPollsPerBatch'))
     , @MaxBatches = isnull(@MaxBatches, (select value from SqlBLT.config_setting where procedure_name = N'AggregateMetrics' and setting_name = N'MaxBatches'))
     , @InMemoryWorkTables = isnull(@InMemoryWorkTables, (select value from SqlBLT.config_setting where procedure_name = N'AggregateMetrics' and setting_name = N'InMemoryWorkTables'));
if isnull(@MaxPollsPerBatch, 0) < 1 or isnull(@MaxBatches, 0) < 1 or @InMemoryWorkTables is null
begin
   raiserror('SqlBLT.AggregateMetrics: @MaxPollsPerBatch and @MaxBatches take 1 or more; @InMemoryWorkTables takes 0 or 1; a parameter that is not passed takes its value from SqlBLT.config_setting, which must hold its row', 16, 1);
   return;
end
declare @lock int;
exec @lock = sp_getapplock @Resource = N'SqlBLT.AggregateMetrics', @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
if @lock < 0 return;                                                                                         /* another execution holds the lock */
declare @after datetime, @from datetime, @to datetime, @polls int, @batch int = 0, @aggregate_id int, @version char(13) = (select top (1) version from SqlBLT.config_version order by installed desc, version desc)
      , @rows int, @n2 int, @n3 int, @n4 int, @msg nvarchar(2048), @mo bit, @pt datetime, @first datetime, @ks int, @ka int;
/* where the batches are staged */
if @InMemoryWorkTables = 1 and (object_id('SqlBLT.metric_agg_polls', 'U') is null or object_id('SqlBLT.metric_agg_rows', 'U') is null)
begin try
   if object_id('SqlBLT.metric_agg_polls', 'U') is null
      exec (N'create table SqlBLT.metric_agg_polls (poll datetime not null, grain tinyint not null, agg_time datetime not null, seconds int not null , constraint pk_metric_agg_polls primary key nonclustered (poll, grain) , index ix_metric_agg_polls_poll hash (poll) with (bucket_count = 1024)) with (memory_optimized = on, durability = schema_only);');
   if object_id('SqlBLT.metric_agg_rows', 'U') is null
      exec (N'create table SqlBLT.metric_agg_rows (grain tinyint not null, agg_time datetime not null, metric_id smallint not null, scope_id int not null , samples int not null, seconds int not null, value_sum float not null, value_min float not null, value_max float not null , last_now datetime not null, value_last float null , constraint pk_metric_agg_rows primary key nonclustered (grain, agg_time, metric_id, scope_id)) with (memory_optimized = on, durability = schema_only);');
end try
begin catch
   set @msg = error_message();
   exec sp_releaseapplock @Resource = N'SqlBLT.AggregateMetrics', @LockOwner = N'Session';
   raiserror('SqlBLT.AggregateMetrics: @InMemoryWorkTables = 1, and the memory-optimized work tables could not be created (the database needs a MEMORY_OPTIMIZED_DATA filegroup): %s', 16, 1, @msg);
   return;
end catch
set @mo = case when @InMemoryWorkTables = 0 then 0 when object_id('SqlBLT.metric_agg_polls', 'U') is not null and object_id('SqlBLT.metric_agg_rows', 'U') is not null then 1 else 0 end;
/* the first run that was ever aggregated: a row's seconds count the runs from it on */
select @first = min(polls_from) from SqlBLT.log_metrics_aggregate where outcome = 'completed';
if @mo = 1
   while @batch < @MaxBatches
   begin
      set @batch += 1;
      select @after = max(polls_to) from SqlBLT.log_metrics_aggregate where outcome = 'completed';
      if @after is null set @after = '19000101';
      delete from SqlBLT.metric_agg_polls with (snapshot);
      insert SqlBLT.metric_agg_polls with (snapshot) (poll, grain, agg_time, seconds)
      select l.[now], g.grain, g.agg_time, isnull(l.seconds, 0)
      from   (select top (@MaxPollsPerBatch) [now], seconds from SqlBLT.log_metrics where [now] > @after order by [now]) l
      cross apply (values (2, dateadd(minute, datediff(minute, 0, l.[now]), 0))
                        , (3, dateadd(hour, datediff(hour, 0, l.[now]), 0))
                        , (4, convert(datetime, convert(date, l.[now])))) g (grain, agg_time);
      if @@rowcount = 0 break;
      select @from = min(poll), @to = max(poll), @polls = count(distinct poll) from SqlBLT.metric_agg_polls with (snapshot);
      if @first is null set @first = @from;
      insert SqlBLT.log_metrics_aggregate (started, version, polls_from, polls_to, polls, outcome) values (getdate(), @version, @from, @to, @polls, 'started');
      set @aggregate_id = scope_identity();
      begin try
         begin transaction;
         delete from SqlBLT.metric_agg_rows with (snapshot);
         insert SqlBLT.metric_agg_rows with (snapshot) (grain, agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, last_now)
         select p.grain, p.agg_time, b.metric_id, b.scope_id, count(*), 0, sum(b.value), min(b.value), max(b.value), max(b.[now])
         from   SqlBLT.metric_base b
         join   SqlBLT.metric_agg_polls p with (snapshot) on p.poll = b.[now]
         where  b.[now] >= @from and b.[now] <= @to
         group by p.grain, p.agg_time, b.metric_id, b.scope_id
         option (recompile);
         set @rows = @@rowcount;
         update g set g.value_last = b.value
         from   SqlBLT.metric_agg_rows g with (snapshot)
         join   SqlBLT.metric_base b with (forceseek) on b.[now] = g.last_now and b.metric_id = g.metric_id and b.scope_id = g.scope_id
         option (recompile);
         update g set g.seconds = k.seconds
         from   SqlBLT.metric_agg_rows g with (snapshot)
         join   (select grain, agg_time, seconds = sum(seconds) from SqlBLT.metric_agg_polls with (snapshot) group by grain, agg_time) k on k.grain = g.grain and k.agg_time = g.agg_time
         option (recompile);
         set @n2 = 0;
         select @pt = min(agg_time) from SqlBLT.metric_agg_rows with (snapshot) where grain = 2;
         while @pt is not null
         begin
            update a
            set    a.samples += g.samples, a.seconds += g.seconds, a.value_sum += g.value_sum
                 , a.value_min = case when g.value_min < a.value_min then g.value_min else a.value_min end
                 , a.value_max = case when g.value_max > a.value_max then g.value_max else a.value_max end
                 , a.value_last = isnull(g.value_last, a.value_last)
            from   SqlBLT.metric_agg_rows g with (snapshot)
            join   SqlBLT.metric_minute a with (forceseek) on a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id
            where  g.grain = 2 and $partition.pfSqlBLTMetricMinute(a.agg_time) = $partition.pfSqlBLTMetricMinute(@pt)
            option (recompile);
            set @n2 += @@rowcount;
            select @pt = min(agg_time) from SqlBLT.metric_agg_rows with (snapshot) where grain = 2 and $partition.pfSqlBLTMetricMinute(agg_time) > $partition.pfSqlBLTMetricMinute(@pt);
         end
         /* the minute that the batch shares with the runs before it: its rows without a sample in the batch take the batch's seconds all
            the same, and the rows about to be inserted for it take the seconds of every run of the minute */
         set @pt = dateadd(minute, datediff(minute, 0, @from), 0);
         select @ks = sum(seconds) from SqlBLT.metric_agg_polls with (snapshot) where grain = 2 and agg_time = @pt;
         select @ka = isnull(sum(isnull(seconds, 0)), 0) from SqlBLT.log_metrics where [now] >= @pt and [now] < dateadd(minute, 1, @pt) and [now] >= @first and [now] <= @to;
         if @ka > @ks
         begin
            update a
            set    a.seconds += @ks
            from   (select distinct b.metric_id, b.scope_id from SqlBLT.metric_base b where b.[now] >= @pt and b.[now] < @from) p
            join   SqlBLT.metric_minute a with (forceseek) on a.agg_time = @pt and a.metric_id = p.metric_id and a.scope_id = p.scope_id
            where  $partition.pfSqlBLTMetricMinute(a.agg_time) = $partition.pfSqlBLTMetricMinute(@pt)
              and  not exists (select 1 from SqlBLT.metric_agg_rows g with (snapshot) where g.grain = 2 and g.agg_time = @pt and g.metric_id = p.metric_id and g.scope_id = p.scope_id)
            option (recompile);
            update g set g.seconds = @ka from SqlBLT.metric_agg_rows g with (snapshot) where g.grain = 2 and g.agg_time = @pt
            option (recompile);
         end
         insert SqlBLT.metric_minute (agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, value_last)
         select g.agg_time, g.metric_id, g.scope_id, g.samples, g.seconds, g.value_sum, g.value_min, g.value_max, isnull(g.value_last, g.value_max)
         from   SqlBLT.metric_agg_rows g with (snapshot)
         where  g.grain = 2 and not exists (select 1 from SqlBLT.metric_minute a with (forceseek) where a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id)
         option (recompile);
         set @n2 += @@rowcount;
         set @n3 = 0;
         select @pt = min(agg_time) from SqlBLT.metric_agg_rows with (snapshot) where grain = 3;
         while @pt is not null
         begin
            update a
            set    a.samples += g.samples, a.seconds += g.seconds, a.value_sum += g.value_sum
                 , a.value_min = case when g.value_min < a.value_min then g.value_min else a.value_min end
                 , a.value_max = case when g.value_max > a.value_max then g.value_max else a.value_max end
                 , a.value_last = isnull(g.value_last, a.value_last)
            from   SqlBLT.metric_agg_rows g with (snapshot)
            join   SqlBLT.metric_hour a with (forceseek) on a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id
            where  g.grain = 3 and $partition.pfSqlBLTMetricHour(a.agg_time) = $partition.pfSqlBLTMetricHour(@pt)
            option (recompile);
            set @n3 += @@rowcount;
            select @pt = min(agg_time) from SqlBLT.metric_agg_rows with (snapshot) where grain = 3 and $partition.pfSqlBLTMetricHour(agg_time) > $partition.pfSqlBLTMetricHour(@pt);
         end
         /* the batch's hours in turn: the rows of the hour without a sample in the batch take the batch's seconds all the same, and the
            rows about to be inserted for it take the seconds of every run of the hour so far */
         select @pt = min(agg_time) from SqlBLT.metric_agg_polls with (snapshot) where grain = 3;
         while @pt is not null
         begin
            select @ks = sum(seconds) from SqlBLT.metric_agg_polls with (snapshot) where grain = 3 and agg_time = @pt;
            select @ka = isnull(sum(isnull(seconds, 0)), 0) from SqlBLT.log_metrics where [now] >= @pt and [now] < dateadd(hour, 1, @pt) and [now] >= @first and [now] <= @to;
            update a
            set    a.seconds += @ks
            from   SqlBLT.metric_hour a
            where  a.agg_time = @pt and $partition.pfSqlBLTMetricHour(a.agg_time) = $partition.pfSqlBLTMetricHour(@pt)
              and  not exists (select 1 from SqlBLT.metric_agg_rows g with (snapshot) where g.grain = 3 and g.agg_time = @pt and g.metric_id = a.metric_id and g.scope_id = a.scope_id)
            option (recompile);
            update g set g.seconds = @ka from SqlBLT.metric_agg_rows g with (snapshot) where g.grain = 3 and g.agg_time = @pt
            option (recompile);
            select @pt = min(agg_time) from SqlBLT.metric_agg_polls with (snapshot) where grain = 3 and agg_time > @pt;
         end
         insert SqlBLT.metric_hour (agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, value_last)
         select g.agg_time, g.metric_id, g.scope_id, g.samples, g.seconds, g.value_sum, g.value_min, g.value_max, isnull(g.value_last, g.value_max)
         from   SqlBLT.metric_agg_rows g with (snapshot)
         where  g.grain = 3 and not exists (select 1 from SqlBLT.metric_hour a with (forceseek) where a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id)
         option (recompile);
         set @n3 += @@rowcount;
         set @n4 = 0;
         select @pt = min(agg_time) from SqlBLT.metric_agg_rows with (snapshot) where grain = 4;
         while @pt is not null
         begin
            update a
            set    a.samples += g.samples, a.seconds += g.seconds, a.value_sum += g.value_sum
                 , a.value_min = case when g.value_min < a.value_min then g.value_min else a.value_min end
                 , a.value_max = case when g.value_max > a.value_max then g.value_max else a.value_max end
                 , a.value_last = isnull(g.value_last, a.value_last)
            from   SqlBLT.metric_agg_rows g with (snapshot)
            join   SqlBLT.metric_day a with (forceseek) on a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id
            where  g.grain = 4 and $partition.pfSqlBLTMetricDay(a.agg_time) = $partition.pfSqlBLTMetricDay(@pt)
            option (recompile);
            set @n4 += @@rowcount;
            select @pt = min(agg_time) from SqlBLT.metric_agg_rows with (snapshot) where grain = 4 and $partition.pfSqlBLTMetricDay(agg_time) > $partition.pfSqlBLTMetricDay(@pt);
         end
         /* the batch's days in turn: the rows of the day without a sample in the batch take the batch's seconds all the same, and the
            rows about to be inserted for it take the seconds of every run of the day so far */
         select @pt = min(agg_time) from SqlBLT.metric_agg_polls with (snapshot) where grain = 4;
         while @pt is not null
         begin
            select @ks = sum(seconds) from SqlBLT.metric_agg_polls with (snapshot) where grain = 4 and agg_time = @pt;
            select @ka = isnull(sum(isnull(seconds, 0)), 0) from SqlBLT.log_metrics where [now] >= @pt and [now] < dateadd(day, 1, @pt) and [now] >= @first and [now] <= @to;
            update a
            set    a.seconds += @ks
            from   SqlBLT.metric_day a
            where  a.agg_time = @pt and $partition.pfSqlBLTMetricDay(a.agg_time) = $partition.pfSqlBLTMetricDay(@pt)
              and  not exists (select 1 from SqlBLT.metric_agg_rows g with (snapshot) where g.grain = 4 and g.agg_time = @pt and g.metric_id = a.metric_id and g.scope_id = a.scope_id)
            option (recompile);
            update g set g.seconds = @ka from SqlBLT.metric_agg_rows g with (snapshot) where g.grain = 4 and g.agg_time = @pt
            option (recompile);
            select @pt = min(agg_time) from SqlBLT.metric_agg_polls with (snapshot) where grain = 4 and agg_time > @pt;
         end
         insert SqlBLT.metric_day (agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, value_last)
         select g.agg_time, g.metric_id, g.scope_id, g.samples, g.seconds, g.value_sum, g.value_min, g.value_max, isnull(g.value_last, g.value_max)
         from   SqlBLT.metric_agg_rows g with (snapshot)
         where  g.grain = 4 and not exists (select 1 from SqlBLT.metric_day a with (forceseek) where a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id)
         option (recompile);
         set @n4 += @@rowcount;
         update a
         set    ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'completed', rows_read = @rows, rows_minute = @n2, rows_hour = @n3, rows_day = @n4
         from   SqlBLT.log_metrics_aggregate a cross apply (select t = getdate()) e
         where  a.aggregate_id = @aggregate_id;
         commit transaction;
      end try
      begin catch
         if @@trancount > 0 rollback transaction;
         set @msg = N'error ' + convert(nvarchar(10), error_number()) + N' in batch ' + convert(nvarchar(10), @aggregate_id) + N': ' + error_message();
         update a set ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'failed', error_message = @msg from SqlBLT.log_metrics_aggregate a cross apply (select t = getdate()) e where a.aggregate_id = @aggregate_id;
         exec sp_releaseapplock @Resource = N'SqlBLT.AggregateMetrics', @LockOwner = N'Session';
         raiserror('SqlBLT.AggregateMetrics: %s', 16, 1, @msg);
         return;
      end catch
   end
else
begin
   create table #polls (poll datetime not null primary key, seconds int not null);
   create table #bucket (grain tinyint not null, agg_time datetime not null, seconds int not null, primary key clustered (grain, agg_time));
   create table #g (
       grain tinyint not null, agg_time datetime not null, metric_id smallint not null, scope_id int not null
     , samples int not null, seconds int not null, value_sum float not null, value_min float not null, value_max float not null, last_now datetime not null, value_last float null
     , primary key clustered (grain, agg_time, metric_id, scope_id));
   while @batch < @MaxBatches
   begin
      set @batch += 1;
      select @after = max(polls_to) from SqlBLT.log_metrics_aggregate where outcome = 'completed';
      if @after is null set @after = '19000101';
      truncate table #polls;
      insert #polls (poll, seconds) select top (@MaxPollsPerBatch) [now], isnull(seconds, 0) from SqlBLT.log_metrics where [now] > @after order by [now];
      if @@rowcount = 0 break;
      select @from = min(poll), @to = max(poll), @polls = count(*) from #polls;
      if @first is null set @first = @from;
      insert SqlBLT.log_metrics_aggregate (started, version, polls_from, polls_to, polls, outcome) values (getdate(), @version, @from, @to, @polls, 'started');
      set @aggregate_id = scope_identity();
      begin try
         begin transaction;
         truncate table #g; truncate table #bucket;
         /* the seconds each bucket covers: the intervals of the batch's runs in it, whatever rows a metric has there */
         insert #bucket (grain, agg_time, seconds)
         select g.grain, g.agg_time, sum(p.seconds)
         from   #polls p
         cross apply (select grain = 2, agg_time = dateadd(minute, datediff(minute, 0, p.poll), 0)
                      union all select 3, dateadd(hour, datediff(hour, 0, p.poll), 0)
                      union all select 4, convert(datetime, convert(date, p.poll))) g
         group by g.grain, g.agg_time;
         insert #g (grain, agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, last_now)
         select g.grain, g.agg_time, b.metric_id, b.scope_id, count(*), 0, sum(b.value), min(b.value), max(b.value), max(b.[now])
         from   SqlBLT.metric_base b
         join   #polls p on p.poll = b.[now]
         cross apply (select grain = 2, agg_time = dateadd(minute, datediff(minute, 0, b.[now]), 0)
                      union all select 3, dateadd(hour, datediff(hour, 0, b.[now]), 0)
                      union all select 4, convert(datetime, convert(date, b.[now]))) g
         where  b.[now] >= @from and b.[now] <= @to
         group by g.grain, g.agg_time, b.metric_id, b.scope_id;
         set @rows = @@rowcount;
         update g set g.value_last = b.value from #g g join SqlBLT.metric_base b on b.[now] = g.last_now and b.metric_id = g.metric_id and b.scope_id = g.scope_id;
         update g set g.seconds = k.seconds from #g g join #bucket k on k.grain = g.grain and k.agg_time = g.agg_time;
         set @n2 = 0;
         select @pt = min(agg_time) from #g where grain = 2;
         while @pt is not null
         begin
            update a
            set    a.samples += g.samples, a.seconds += g.seconds, a.value_sum += g.value_sum
                 , a.value_min = case when g.value_min < a.value_min then g.value_min else a.value_min end
                 , a.value_max = case when g.value_max > a.value_max then g.value_max else a.value_max end
                 , a.value_last = isnull(g.value_last, a.value_last)
            from   #g g
            join   SqlBLT.metric_minute a with (forceseek) on a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id
            where  g.grain = 2 and $partition.pfSqlBLTMetricMinute(a.agg_time) = $partition.pfSqlBLTMetricMinute(@pt);
            set @n2 += @@rowcount;
            select @pt = min(agg_time) from #g where grain = 2 and $partition.pfSqlBLTMetricMinute(agg_time) > $partition.pfSqlBLTMetricMinute(@pt);
         end
         /* the minute that the batch shares with the runs before it: its rows without a sample in the batch take the batch's seconds all
            the same, and the rows about to be inserted for it take the seconds of every run of the minute */
         set @pt = dateadd(minute, datediff(minute, 0, @from), 0);
         select @ks = sum(seconds) from #bucket where grain = 2 and agg_time = @pt;
         select @ka = isnull(sum(isnull(seconds, 0)), 0) from SqlBLT.log_metrics where [now] >= @pt and [now] < dateadd(minute, 1, @pt) and [now] >= @first and [now] <= @to;
         if @ka > @ks
         begin
            update a
            set    a.seconds += @ks
            from   (select distinct b.metric_id, b.scope_id from SqlBLT.metric_base b where b.[now] >= @pt and b.[now] < @from) p
            join   SqlBLT.metric_minute a with (forceseek) on a.agg_time = @pt and a.metric_id = p.metric_id and a.scope_id = p.scope_id
            where  $partition.pfSqlBLTMetricMinute(a.agg_time) = $partition.pfSqlBLTMetricMinute(@pt)
              and  not exists (select 1 from #g g where g.grain = 2 and g.agg_time = @pt and g.metric_id = p.metric_id and g.scope_id = p.scope_id);
            update g set g.seconds = @ka from #g g where g.grain = 2 and g.agg_time = @pt;
         end
         insert SqlBLT.metric_minute (agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, value_last)
         select g.agg_time, g.metric_id, g.scope_id, g.samples, g.seconds, g.value_sum, g.value_min, g.value_max, isnull(g.value_last, g.value_max)
         from   #g g
         where  g.grain = 2 and not exists (select 1 from SqlBLT.metric_minute a with (forceseek) where a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id);
         set @n2 += @@rowcount;
         set @n3 = 0;
         select @pt = min(agg_time) from #g where grain = 3;
         while @pt is not null
         begin
            update a
            set    a.samples += g.samples, a.seconds += g.seconds, a.value_sum += g.value_sum
                 , a.value_min = case when g.value_min < a.value_min then g.value_min else a.value_min end
                 , a.value_max = case when g.value_max > a.value_max then g.value_max else a.value_max end
                 , a.value_last = isnull(g.value_last, a.value_last)
            from   #g g
            join   SqlBLT.metric_hour a with (forceseek) on a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id
            where  g.grain = 3 and $partition.pfSqlBLTMetricHour(a.agg_time) = $partition.pfSqlBLTMetricHour(@pt);
            set @n3 += @@rowcount;
            select @pt = min(agg_time) from #g where grain = 3 and $partition.pfSqlBLTMetricHour(agg_time) > $partition.pfSqlBLTMetricHour(@pt);
         end
         /* the batch's hours in turn: the rows of the hour without a sample in the batch take the batch's seconds all the same, and the
            rows about to be inserted for it take the seconds of every run of the hour so far */
         select @pt = min(agg_time) from #bucket where grain = 3;
         while @pt is not null
         begin
            select @ks = sum(seconds) from #bucket where grain = 3 and agg_time = @pt;
            select @ka = isnull(sum(isnull(seconds, 0)), 0) from SqlBLT.log_metrics where [now] >= @pt and [now] < dateadd(hour, 1, @pt) and [now] >= @first and [now] <= @to;
            update a
            set    a.seconds += @ks
            from   SqlBLT.metric_hour a
            where  a.agg_time = @pt and $partition.pfSqlBLTMetricHour(a.agg_time) = $partition.pfSqlBLTMetricHour(@pt)
              and  not exists (select 1 from #g g where g.grain = 3 and g.agg_time = @pt and g.metric_id = a.metric_id and g.scope_id = a.scope_id);
            update g set g.seconds = @ka from #g g where g.grain = 3 and g.agg_time = @pt;
            select @pt = min(agg_time) from #bucket where grain = 3 and agg_time > @pt;
         end
         insert SqlBLT.metric_hour (agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, value_last)
         select g.agg_time, g.metric_id, g.scope_id, g.samples, g.seconds, g.value_sum, g.value_min, g.value_max, isnull(g.value_last, g.value_max)
         from   #g g
         where  g.grain = 3 and not exists (select 1 from SqlBLT.metric_hour a with (forceseek) where a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id);
         set @n3 += @@rowcount;
         set @n4 = 0;
         select @pt = min(agg_time) from #g where grain = 4;
         while @pt is not null
         begin
            update a
            set    a.samples += g.samples, a.seconds += g.seconds, a.value_sum += g.value_sum
                 , a.value_min = case when g.value_min < a.value_min then g.value_min else a.value_min end
                 , a.value_max = case when g.value_max > a.value_max then g.value_max else a.value_max end
                 , a.value_last = isnull(g.value_last, a.value_last)
            from   #g g
            join   SqlBLT.metric_day a with (forceseek) on a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id
            where  g.grain = 4 and $partition.pfSqlBLTMetricDay(a.agg_time) = $partition.pfSqlBLTMetricDay(@pt);
            set @n4 += @@rowcount;
            select @pt = min(agg_time) from #g where grain = 4 and $partition.pfSqlBLTMetricDay(agg_time) > $partition.pfSqlBLTMetricDay(@pt);
         end
         /* the batch's days in turn: the rows of the day without a sample in the batch take the batch's seconds all the same, and the
            rows about to be inserted for it take the seconds of every run of the day so far */
         select @pt = min(agg_time) from #bucket where grain = 4;
         while @pt is not null
         begin
            select @ks = sum(seconds) from #bucket where grain = 4 and agg_time = @pt;
            select @ka = isnull(sum(isnull(seconds, 0)), 0) from SqlBLT.log_metrics where [now] >= @pt and [now] < dateadd(day, 1, @pt) and [now] >= @first and [now] <= @to;
            update a
            set    a.seconds += @ks
            from   SqlBLT.metric_day a
            where  a.agg_time = @pt and $partition.pfSqlBLTMetricDay(a.agg_time) = $partition.pfSqlBLTMetricDay(@pt)
              and  not exists (select 1 from #g g where g.grain = 4 and g.agg_time = @pt and g.metric_id = a.metric_id and g.scope_id = a.scope_id);
            update g set g.seconds = @ka from #g g where g.grain = 4 and g.agg_time = @pt;
            select @pt = min(agg_time) from #bucket where grain = 4 and agg_time > @pt;
         end
         insert SqlBLT.metric_day (agg_time, metric_id, scope_id, samples, seconds, value_sum, value_min, value_max, value_last)
         select g.agg_time, g.metric_id, g.scope_id, g.samples, g.seconds, g.value_sum, g.value_min, g.value_max, isnull(g.value_last, g.value_max)
         from   #g g
         where  g.grain = 4 and not exists (select 1 from SqlBLT.metric_day a with (forceseek) where a.agg_time = g.agg_time and a.metric_id = g.metric_id and a.scope_id = g.scope_id);
         set @n4 += @@rowcount;
         update a
         set    ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'completed', rows_read = @rows, rows_minute = @n2, rows_hour = @n3, rows_day = @n4
         from   SqlBLT.log_metrics_aggregate a cross apply (select t = getdate()) e
         where  a.aggregate_id = @aggregate_id;
         commit transaction;
      end try
      begin catch
         if @@trancount > 0 rollback transaction;
         set @msg = N'error ' + convert(nvarchar(10), error_number()) + N' in batch ' + convert(nvarchar(10), @aggregate_id) + N': ' + error_message();
         update a set ended = e.t, ms_total = datediff(millisecond, a.started, e.t), outcome = 'failed', error_message = @msg from SqlBLT.log_metrics_aggregate a cross apply (select t = getdate()) e where a.aggregate_id = @aggregate_id;
         exec sp_releaseapplock @Resource = N'SqlBLT.AggregateMetrics', @LockOwner = N'Session';
         raiserror('SqlBLT.AggregateMetrics: %s', 16, 1, @msg);
         return;
      end catch
   end
end
exec sp_releaseapplock @Resource = N'SqlBLT.AggregateMetrics', @LockOwner = N'Session';
/* the log of a database that holds In-Memory OLTP checkpoint files (a memory-optimized table exists or has existed in it) is not
   truncated at automatic checkpoints: two checkpoints truncate it */
if is_srvrolemember('sysadmin') = 1 or is_member('db_owner') = 1
   if exists (select 1 from sys.dm_db_xtp_checkpoint_files)
   begin
      checkpoint;
      checkpoint;
   end
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.AggregateMetrics';
/*[[ SqlBLT.SetForeignKeys ]]
/* SqlBLT.SetForeignKeys
   Creates or drops the foreign keys of the SqlBLT tables: all of them, or those of the tables of one section. An installation
   has no foreign key until this procedure is called: SqlBLT works without them, and they are there for whoever wants the
   database to enforce or to show its structure. The foreign keys are listed here and nowhere else. Each is named
   fk_<table>_<column>, has one column, and takes no action on delete or update.
   @Enable = 1 creates the foreign keys that are missing. With @Check = 1 they are created WITH CHECK: SQL Server validates the
   rows present, which reads the table once per foreign key, and the foreign key is trusted; a foreign key that exists but is
   disabled or not trusted is validated and enabled as well. With @Check = 0 they are created WITH NOCHECK: nothing is read,
   the rows present are not validated, the rows written from then on are; a disabled foreign key is enabled without validation.
   @Enable = 0 drops them.
   A section is the group of the tables that hold the foreign key columns: capture (SqlBLT.session_base), dictionaries
   (ref_value, ref_sqltext_key, ref_qplan_key, ref_qplan_hash, ref_request, ref_counts, ref_query_missing_index, ref_qplan_attribute,
   ref_qplan_time, ref_qplan_column, ref_qplan_index, ref_qplan_convert, ref_qplan_att_no_statistics, ref_qplan_att_convert,
   ref_qplan_att_unmatched_index, ref_query_qplan_attribute), aggregates
   (agg_second, agg_minute, agg_hour, agg_day), metrics (metric_base, metric_minute, metric_hour, metric_day), logging
   (log_maintenance_partition) and size (size_object, size_table, size_partition).
   With a foreign key in place every insert into its table looks up the row it references, and a delete from the referenced
   table reads the tables that reference it; without the foreign keys SqlBLT works the same and writes faster. Creating or
   dropping a foreign key takes a schema modification lock on both of its tables for the statement: on a database that holds
   rows, stop the SqlBLT jobs before creating foreign keys WITH CHECK.
   Returns one row per section: the foreign keys it has, and how many were created, validated, enabled, dropped or failed, with
   the time. A foreign key that cannot be created or validated (rows without a parent row) is returned with its error in a
   second result set; the others are still done, and the procedure then raises an error. */
create procedure SqlBLT.SetForeignKeys
   @Enable   bit                    /* 1 = create the foreign keys, 0 = drop them */
 , @Section  varchar(20) = null     /* capture, dictionaries, aggregates, metrics, logging or size: the foreign keys of the tables of that section; null = every section */
 , @Check    bit         = 1        /* with @Enable = 1: 1 = WITH CHECK (the rows present are validated), 0 = WITH NOCHECK */
as
begin
set nocount on;
if @Enable is null or @Check is null or (@Section is not null and @Section not in ('capture', 'dictionaries', 'aggregates', 'metrics', 'logging', 'size'))
begin
   raiserror('SqlBLT.SetForeignKeys: @Enable takes 1 (create) or 0 (drop); @Section takes capture, dictionaries, aggregates, metrics, logging, size or null (every section); @Check takes 1 (WITH CHECK) or 0 (WITH NOCHECK)', 16, 1);
   return;
end
declare @fk table (id int identity(1, 1) not null primary key, section varchar(20) collate database_default not null
                 , tbl sysname collate database_default not null, col sysname collate database_default not null
                 , ref_tbl sysname collate database_default not null, ref_col sysname collate database_default not null
                 , action varchar(10) collate database_default null, ms int null, error nvarchar(2048) collate database_default null);
insert @fk (section, tbl, col, ref_tbl, ref_col) values
  ('capture',      N'session_base',              N'req_status_id',        N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'session_status_id',    N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'command_id',           N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'conn_db_id',           N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'auth_db_id',           N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'sqltext_objname_id',   N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_dbname_id',       N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_schname_id',      N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_objname_id',      N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_object_type_id',  N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_indexname_id',    N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_filename_id',     N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_filepath_id',     N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_resource_id',     N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'last_wait_type_id',    N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'wait_type_id',         N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'task_wait_type_id',    N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'req_mode_id',          N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'tran_name_id',         N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'resource_type_id',     N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'resource_subtype_id',  N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'resource_descr_id',    N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'host_name_id',         N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'program_name_id',      N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'client_interface_id',  N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'login_name_id',        N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'net_transport_id',     N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'protocol_type_id',     N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'encrypt_option_id',    N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'auth_scheme_id',       N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'client_net_addr_id',   N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'local_net_addr_id',    N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'error_message_id',     N'ref_value',       N'bpat_value_id')
, ('capture',      N'session_base',              N'sqltextid',            N'ref_sqltext',     N'sqltextid')
, ('capture',      N'session_base',              N'qplanid',              N'ref_qplan',       N'qplanid')
, ('capture',      N'session_base',                N'qplan_att_id',           N'ref_qplan_attribute', N'qplan_att_id')
, ('capture',      N'session_base',                N'qplan_time_id',          N'ref_qplan_time',    N'qplan_time_id')
, ('dictionaries', N'ref_value',                 N'bpat_id',              N'ref_type',        N'bpat_id')
, ('dictionaries', N'ref_sqltext_key',           N'sqltextid',            N'ref_sqltext',     N'sqltextid')
, ('dictionaries', N'ref_qplan_key',             N'qplanid',              N'ref_qplan',       N'qplanid')
, ('dictionaries', N'ref_qplan_hash',            N'qplanid',              N'ref_qplan',       N'qplanid')
, ('dictionaries', N'ref_request',               N'sqltextid_first',      N'ref_sqltext',     N'sqltextid')
, ('dictionaries', N'ref_request',               N'sqltextid_last',       N'ref_sqltext',     N'sqltextid')
, ('dictionaries', N'ref_request',               N'qplanid_last',         N'ref_qplan',       N'qplanid')
, ('dictionaries', N'ref_counts',                N'objid',                N'size_object',     N'objid')
, ('dictionaries', N'ref_counts',                N'ref_objid',            N'size_object',     N'objid')
, ('dictionaries', N'ref_query_missing_index',   N'sqltextid',            N'ref_sqltext',     N'sqltextid')
, ('dictionaries', N'ref_query_missing_index',   N'missing_index_id',     N'ref_missing_index', N'missing_index_id')
, ('dictionaries', N'ref_qplan_attribute',         N'qplanid',                N'ref_qplan',         N'qplanid')
, ('dictionaries', N'ref_qplan_time',              N'qplanid',                N'ref_qplan',         N'qplanid')
, ('dictionaries', N'ref_qplan_convert',           N'qplan_column_id',        N'ref_qplan_column',  N'qplan_column_id')
, ('dictionaries', N'ref_qplan_att_no_statistics', N'qplan_att_id',           N'ref_qplan_attribute', N'qplan_att_id')
, ('dictionaries', N'ref_qplan_att_no_statistics', N'qplan_column_id',        N'ref_qplan_column',  N'qplan_column_id')
, ('dictionaries', N'ref_qplan_att_convert',       N'qplan_att_id',           N'ref_qplan_attribute', N'qplan_att_id')
, ('dictionaries', N'ref_qplan_att_convert',       N'qplan_convert_id',       N'ref_qplan_convert', N'qplan_convert_id')
, ('dictionaries', N'ref_qplan_att_unmatched_index', N'qplan_att_id',           N'ref_qplan_attribute', N'qplan_att_id')
, ('dictionaries', N'ref_qplan_att_unmatched_index', N'qplan_index_id',         N'ref_qplan_index',   N'qplan_index_id')
, ('dictionaries', N'ref_query_qplan_attribute',   N'sqltextid',              N'ref_sqltext',       N'sqltextid')
, ('dictionaries', N'ref_query_qplan_attribute',   N'qplan_att_id',           N'ref_qplan_attribute', N'qplan_att_id')
, ('dictionaries', N'ref_qplan_attribute',        N'plan_guide_db_id',       N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_attribute',        N'plan_guide_name_id',     N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_attribute',        N'non_parallel_plan_reason_id', N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_attribute',        N'optm_early_abort_reason_id', N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_column',           N'dbname_id',              N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_column',           N'schname_id',             N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_column',           N'objname_id',             N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_index',            N'dbname_id',              N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_index',            N'schname_id',             N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_index',            N'objname_id',             N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_convert',          N'convert_issue_id',       N'ref_qplan_value',   N'qplan_value_id')
, ('dictionaries', N'ref_qplan_convert',          N'to_type_id',             N'ref_qplan_value',   N'qplan_value_id')
, ('aggregates',   N'agg_second',                N'set_id',               N'agg_set',         N'set_id')
, ('aggregates',   N'agg_second',                N'database_id',          N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'wait_dbname_id',       N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'wait_schname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'wait_objname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'program_name_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'sqltextid',            N'ref_sqltext',     N'sqltextid')
, ('aggregates',   N'agg_second',                N'host_name_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'login_name_id',        N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'wait_type_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'qplanid',              N'ref_qplan',       N'qplanid')
, ('aggregates',   N'agg_second',                N'resource_type_id',     N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_second',                N'request_id',           N'ref_request',     N'request_id')
, ('aggregates',   N'agg_minute',                N'set_id',               N'agg_set',         N'set_id')
, ('aggregates',   N'agg_minute',                N'database_id',          N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'wait_dbname_id',       N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'wait_schname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'wait_objname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'program_name_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'sqltextid',            N'ref_sqltext',     N'sqltextid')
, ('aggregates',   N'agg_minute',                N'host_name_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'login_name_id',        N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'wait_type_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'qplanid',              N'ref_qplan',       N'qplanid')
, ('aggregates',   N'agg_minute',                N'resource_type_id',     N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_minute',                N'request_id',           N'ref_request',     N'request_id')
, ('aggregates',   N'agg_hour',                  N'set_id',               N'agg_set',         N'set_id')
, ('aggregates',   N'agg_hour',                  N'database_id',          N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'wait_dbname_id',       N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'wait_schname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'wait_objname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'program_name_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'sqltextid',            N'ref_sqltext',     N'sqltextid')
, ('aggregates',   N'agg_hour',                  N'host_name_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'login_name_id',        N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'wait_type_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'qplanid',              N'ref_qplan',       N'qplanid')
, ('aggregates',   N'agg_hour',                  N'resource_type_id',     N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_hour',                  N'request_id',           N'ref_request',     N'request_id')
, ('aggregates',   N'agg_day',                   N'set_id',               N'agg_set',         N'set_id')
, ('aggregates',   N'agg_day',                   N'database_id',          N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'wait_dbname_id',       N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'wait_schname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'wait_objname_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'program_name_id',      N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'sqltextid',            N'ref_sqltext',     N'sqltextid')
, ('aggregates',   N'agg_day',                   N'host_name_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'login_name_id',        N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'wait_type_id',         N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'qplanid',              N'ref_qplan',       N'qplanid')
, ('aggregates',   N'agg_day',                   N'resource_type_id',     N'ref_value',       N'bpat_value_id')
, ('aggregates',   N'agg_day',                   N'request_id',           N'ref_request',     N'request_id')
, ('metrics',      N'metric_base',               N'metric_id',            N'metric',          N'metric_id')
, ('metrics',      N'metric_base',               N'scope_id',             N'metric_scope',    N'scope_id')
, ('metrics',      N'metric_minute',             N'metric_id',            N'metric',          N'metric_id')
, ('metrics',      N'metric_minute',             N'scope_id',             N'metric_scope',    N'scope_id')
, ('metrics',      N'metric_hour',               N'metric_id',            N'metric',          N'metric_id')
, ('metrics',      N'metric_hour',               N'scope_id',             N'metric_scope',    N'scope_id')
, ('metrics',      N'metric_day',                N'metric_id',            N'metric',          N'metric_id')
, ('metrics',      N'metric_day',                N'scope_id',             N'metric_scope',    N'scope_id')
, ('logging',      N'log_maintenance_partition', N'maint_id',             N'log_maintenance', N'maint_id')
, ('size',         N'size_object',               N'typeid',               N'size_type',       N'typeid')
, ('size',         N'size_table',                N'maint_id',             N'log_maintenance', N'maint_id')
, ('size',         N'size_table',                N'objid',                N'size_object',     N'objid')
, ('size',         N'size_partition',            N'maint_id',             N'log_maintenance', N'maint_id')
, ('size',         N'size_partition',            N'objid',                N'size_object',     N'objid');
declare @id int = 0, @tbl sysname, @name sysname, @sql nvarchar(1000), @act varchar(10), @t datetime2, @exists bit, @disabled bit, @untrusted bit, @failed int = 0;
while 1 = 1
begin
   select top (1) @id = id, @tbl = tbl, @name = N'fk_' + tbl + N'_' + col from @fk where id > @id and (@Section is null or section = @Section) order by id;
   if @@rowcount = 0 break;
   select @exists = 0, @disabled = 0, @untrusted = 0, @sql = null;
   select @exists = 1, @disabled = is_disabled, @untrusted = is_not_trusted from sys.foreign_keys where parent_object_id = object_id(N'SqlBLT.' + quotename(@tbl)) and name = @name;
   if @Enable = 1 and @exists = 0
      select @act = 'created', @sql = N'alter table SqlBLT.' + quotename(tbl) + case @Check when 1 then N' with check' else N' with nocheck' end + N' add constraint ' + quotename(@name)
                                  + N' foreign key (' + quotename(col) + N') references SqlBLT.' + quotename(ref_tbl) + N' (' + quotename(ref_col) + N');'
      from   @fk where id = @id;
   else if @Enable = 1 and @Check = 1 and (@disabled = 1 or @untrusted = 1)
      select @act = 'validated', @sql = N'alter table SqlBLT.' + quotename(@tbl) + N' with check check constraint ' + quotename(@name) + N';';
   else if @Enable = 1 and @Check = 0 and @disabled = 1
      select @act = 'enabled', @sql = N'alter table SqlBLT.' + quotename(@tbl) + N' with nocheck check constraint ' + quotename(@name) + N';';
   else if @Enable = 0 and @exists = 1
      select @act = 'dropped', @sql = N'alter table SqlBLT.' + quotename(@tbl) + N' drop constraint ' + quotename(@name) + N';';
   if @sql is null continue;
   set @t = sysdatetime();
   begin try
      exec (@sql);
      update @fk set action = @act, ms = datediff(millisecond, @t, sysdatetime()) where id = @id;
   end try
   begin catch
      update @fk set action = 'failed', ms = datediff(millisecond, @t, sysdatetime()), error = left(error_message(), 2048) where id = @id;
      set @failed += 1;
   end catch
end
select section, foreign_keys = count(*), created = sum(case when action = 'created' then 1 else 0 end), validated = sum(case when action = 'validated' then 1 else 0 end)
     , enabled = sum(case when action = 'enabled' then 1 else 0 end), dropped = sum(case when action = 'dropped' then 1 else 0 end)
     , failed = sum(case when action = 'failed' then 1 else 0 end), ms = isnull(sum(isnull(ms, 0)), 0)
from   @fk where @Section is null or section = @Section
group by section order by min(id);
if @failed > 0
begin
   select foreign_key = N'fk_' + tbl + N'_' + col, table_name = tbl, column_name = col, references_table = ref_tbl, error from @fk where action = 'failed' order by id;
   raiserror('SqlBLT.SetForeignKeys: %d foreign keys could not be created or validated; the second result set names them', 16, 1, @failed);
end
end
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.SetForeignKeys';
end
go

/* ===== SECTION 8: TRIGGERS ===== */
begin
declare @sqlblt_batch nvarchar(max) = (select x.text from sys.dm_exec_requests r cross apply sys.dm_exec_sql_text(r.sql_handle) x where r.session_id = @@spid);
/*[[ SqlBLT.tr_sessions ]]
/* SqlBLT.tr_sessions
   INSTEAD OF INSERT on SqlBLT.sessions: hands the rows to SqlBLT.load_sessions. */
create trigger SqlBLT.tr_sessions on SqlBLT.sessions
instead of insert
as
begin
   set nocount on;
   declare @rows SqlBLT.sessions_rows;
   insert @rows (id, BLT, session_id, blocked, topblock, req_status, session_status, open_trans, elapsed_ms, wait_time_ms, req_cpu_ms, req_logical_reads, req_phys_reads, req_writes, mem_used, command, conn_dbid, conn_db, auth_dbid, auth_db, sqltext_source, sqltext_objname, wait_dbid, wait_dbname, wait_schname, wait_objname, wait_object_type, wait_index_id, wait_indexname, wait_partition_number, wait_filename, wait_filepath, wait_object_id, wait_file_id, wait_resource, last_wait_type, now, connect_time, last_req_end_time, last_req_start_time, wait_type, task_wait_type, task_wait_ms, is_user, req_mode, tran_begin_time, ms_since_tran_begin_time, tran_name, is_implicit_tran, resource_type, resource_subtype, resource_description, resource_associated_entity_id, resource_lock_partition, statement_start_offset, statement_end_offset, query_hash, query_plan_hash, host_name, program_name, host_process_id, client_version, client_interface_name, login_name, tran_isolation_level, lock_timeout, deadlock_priority, net_transport, protocol_type, protocol_version, encrypt_option, auth_scheme, node_affinity, conn_packet_reads, conn_packet_writes, conn_last_read, conn_last_write, net_packet_size, client_net_address, client_tcp_port, local_net_address, local_tcp_port, sql_handle, secs_since_last_req_end, isdbccpage, waittype, qplan_key, plan_handle, sqltext_chash, qplan_chash, percent_complete, est_completion_time, pass, error_number, error_message, req_wait_ms_inc, req_cpu_ms_inc, req_logical_reads_inc, req_phys_reads_inc, req_writes_inc, stmt_wait_ms_inc, stmt_cpu_ms_inc, stmt_logical_reads_inc, stmt_phys_reads_inc, stmt_writes_inc, qplan_att_id, qplan_time_id, sqltext_parsed, sqltext_unparsed, qplan_parsed, qplan_unparsed)
   select id, BLT, session_id, blocked, topblock, req_status, session_status, open_trans, elapsed_ms, wait_time_ms, req_cpu_ms, req_logical_reads, req_phys_reads, req_writes, mem_used, command, conn_dbid, conn_db, auth_dbid, auth_db, sqltext_source, sqltext_objname, wait_dbid, wait_dbname, wait_schname, wait_objname, wait_object_type, wait_index_id, wait_indexname, wait_partition_number, wait_filename, wait_filepath, wait_object_id, wait_file_id, wait_resource, last_wait_type, now, connect_time, last_req_end_time, last_req_start_time, wait_type, task_wait_type, task_wait_ms, is_user, req_mode, tran_begin_time, ms_since_tran_begin_time, tran_name, is_implicit_tran, resource_type, resource_subtype, resource_description, resource_associated_entity_id, resource_lock_partition, statement_start_offset, statement_end_offset, query_hash, query_plan_hash, host_name, program_name, host_process_id, client_version, client_interface_name, login_name, tran_isolation_level, lock_timeout, deadlock_priority, net_transport, protocol_type, protocol_version, encrypt_option, auth_scheme, node_affinity, conn_packet_reads, conn_packet_writes, conn_last_read, conn_last_write, net_packet_size, client_net_address, client_tcp_port, local_net_address, local_tcp_port, sql_handle, secs_since_last_req_end, isdbccpage, waittype, qplan_key, plan_handle, sqltext_chash, qplan_chash, percent_complete, est_completion_time, pass, error_number, error_message, req_wait_ms_inc, req_cpu_ms_inc, req_logical_reads_inc, req_phys_reads_inc, req_writes_inc, stmt_wait_ms_inc, stmt_cpu_ms_inc, stmt_logical_reads_inc, stmt_phys_reads_inc, stmt_writes_inc, qplan_att_id, qplan_time_id, sqltext_parsed, sqltext_unparsed, qplan_parsed, qplan_unparsed from inserted;
   exec SqlBLT.load_sessions @rows;
end;
]]*/
exec #sqlblt_run @sqlblt_batch, N'SqlBLT.tr_sessions';
end
go

/* ===== SECTION 9: SQL SERVER AGENT JOBS ===== */
begin
/* SqlBLT_Collector: SQL Server Agent job with one T-SQL step, CollectSqlBLT, that runs SqlBLT.Collect in this database every 10
   seconds, SqlBLT_Metrics: one T-SQL step, CollectMetricsSqlBLT, that runs SqlBLT.CollectMetrics every 10 seconds, and SqlBLT_Aggregate:
   three T-SQL steps every 10 minutes, AggregateSqlBLT, which runs SqlBLT.Aggregate here (two batches of up to 30 polls each in steady
   state), AggregateMetricsSqlBLT, which runs SqlBLT.AggregateMetrics (its setting InMemoryWorkTables = 1 stages its batches in memory-optimized
   tables: see the procedure before choosing it), then MaintainPartitionsSqlBLT, which runs SqlBLT.MaintainPartitions whatever the outcome of the first step (it does
   nothing but once a day); the three jobs owned by sa (the server principal with sid 0x01, under whatever name). Built as dynamic SQL
   so that the script compiles on Azure SQL Database, which has no SQL Server Agent and gets no jobs. The steps pass no
   parameters: each procedure takes its settings from SqlBLT.config_setting, and SqlBLT.MaintainPartitions the future boundaries and
   the partitions retained of every partition function from SqlBLT.config_partition. */
declare @db sysname = db_name(), @sa sysname, @sql nvarchar(max);
if convert(int, serverproperty('EngineEdition')) = 5 print N'SqlBLT_Collector, SqlBLT_Metrics and SqlBLT_Aggregate not created: Azure SQL Database has no SQL Server Agent';
else
begin
   set @db = replace(@db, N'''', N'''''');
   select @sa = replace(name, N'''', N'''''') from sys.server_principals where sid = 0x01;
   set @sql = N'declare @job binary(16);
exec msdb.dbo.sp_add_job @job_name = N''SqlBLT_Collector'', @enabled = 1, @owner_login_name = N''' + @sa + N''', @description = N''SqlBLT 20261130.1.2: runs SqlBLT.Collect in database ' + @db + N' every 10 seconds'', @job_id = @job output;
exec msdb.dbo.sp_add_jobstep @job_id = @job, @step_name = N''CollectSqlBLT'', @subsystem = N''TSQL'', @database_name = N''' + @db + N'''
   , @command = N''exec SqlBLT.Collect;'', @on_success_action = 1, @on_fail_action = 2;
exec msdb.dbo.sp_add_jobschedule @job_id = @job, @name = N''every 10 seconds'', @enabled = 1, @freq_type = 4, @freq_interval = 1, @freq_subday_type = 2, @freq_subday_interval = 10, @active_start_time = 0;
exec msdb.dbo.sp_add_jobserver @job_id = @job, @server_name = N''(local)'';';
   exec sp_executesql @sql;
   print N'SqlBLT_Collector created: runs SqlBLT.Collect in database ' + @db + N' every 10 seconds, owner ' + @sa;
   set @sql = N'declare @job binary(16);
exec msdb.dbo.sp_add_job @job_name = N''SqlBLT_Metrics'', @enabled = 1, @owner_login_name = N''' + @sa + N''', @description = N''SqlBLT 20261130.1.2: runs SqlBLT.CollectMetrics in database ' + @db + N' every 10 seconds'', @job_id = @job output;
exec msdb.dbo.sp_add_jobstep @job_id = @job, @step_name = N''CollectMetricsSqlBLT'', @subsystem = N''TSQL'', @database_name = N''' + @db + N'''
   , @command = N''exec SqlBLT.CollectMetrics;'', @on_success_action = 1, @on_fail_action = 2;
exec msdb.dbo.sp_add_jobschedule @job_id = @job, @name = N''every 10 seconds'', @enabled = 1, @freq_type = 4, @freq_interval = 1, @freq_subday_type = 2, @freq_subday_interval = 10, @active_start_time = 0;
exec msdb.dbo.sp_add_jobserver @job_id = @job, @server_name = N''(local)'';';
   exec sp_executesql @sql;
   print N'SqlBLT_Metrics created: runs SqlBLT.CollectMetrics in database ' + @db + N' every 10 seconds, owner ' + @sa;
   set @sql = N'declare @job binary(16);
exec msdb.dbo.sp_add_job @job_name = N''SqlBLT_Aggregate'', @enabled = 1, @owner_login_name = N''' + @sa + N''', @description = N''SqlBLT 20261130.1.2: runs SqlBLT.Aggregate, SqlBLT.AggregateMetrics and SqlBLT.MaintainPartitions in database ' + @db + N' every 10 minutes'', @job_id = @job output;
exec msdb.dbo.sp_add_jobstep @job_id = @job, @step_name = N''AggregateSqlBLT'', @subsystem = N''TSQL'', @database_name = N''' + @db + N'''
   , @command = N''exec SqlBLT.Aggregate;'', @on_success_action = 3, @on_fail_action = 3;
exec msdb.dbo.sp_add_jobstep @job_id = @job, @step_name = N''AggregateMetricsSqlBLT'', @subsystem = N''TSQL'', @database_name = N''' + @db + N'''
   , @command = N''exec SqlBLT.AggregateMetrics;'', @on_success_action = 3, @on_fail_action = 3;
exec msdb.dbo.sp_add_jobstep @job_id = @job, @step_name = N''MaintainPartitionsSqlBLT'', @subsystem = N''TSQL'', @database_name = N''' + @db + N'''
   , @command = N''exec SqlBLT.MaintainPartitions;'', @on_success_action = 1, @on_fail_action = 2;
exec msdb.dbo.sp_add_jobschedule @job_id = @job, @name = N''every 10 minutes'', @enabled = 1, @freq_type = 4, @freq_interval = 1, @freq_subday_type = 4, @freq_subday_interval = 10, @active_start_time = 0;
exec msdb.dbo.sp_add_jobserver @job_id = @job, @server_name = N''(local)'';';
   exec sp_executesql @sql;
   print N'SqlBLT_Aggregate created: runs SqlBLT.Aggregate, SqlBLT.AggregateMetrics and SqlBLT.MaintainPartitions in database ' + @db + N' every 10 minutes, owner ' + @sa;
end
end
go

/* ===== SECTION 9B: THE REPORT PROCEDURES ===== */
/* The SqlBLT Portal report procedures (SqlBLTPortal.portal_report, portal_hierarchies, portal_names, portal_statement, portal_request,
   portal_text, portal_plan, portal_metrics, portal_capture, portal_qplan_warnings, portal_version) and the table types portal_ids, portal_metric_keys and portal_text_filters, in the
   schema SqlBLTPortal, owned by dbo like SqlBLT so that the procedures read the SqlBLT tables by ownership chaining; they change nothing,
   and the report application calls them and installs nothing. The database role SqlBLT_Reader, created here with EXECUTE on the schema,
   is all that the application's users need (the guide, section 5.2).
   The procedures look up no catalog metadata of the SqlBLT tables: ownership chaining covers their reads, not object_id or sys.columns, which
   a caller without a permission on the tables cannot see. */
set nocount on;
set quoted_identifier on;
go
if schema_id('SqlBLTPortal') is null exec (N'create schema SqlBLTPortal authorization dbo;');
go
if object_id('SqlBLTPortal.portal_report', 'P') is not null drop procedure SqlBLTPortal.portal_report;
if object_id('SqlBLTPortal.portal_hierarchies', 'P') is not null drop procedure SqlBLTPortal.portal_hierarchies;
if object_id('SqlBLTPortal.portal_names', 'P') is not null drop procedure SqlBLTPortal.portal_names;
if object_id('SqlBLTPortal.portal_statement', 'P') is not null drop procedure SqlBLTPortal.portal_statement;
if object_id('SqlBLTPortal.portal_request', 'P') is not null drop procedure SqlBLTPortal.portal_request;
if object_id('SqlBLTPortal.portal_text', 'P') is not null drop procedure SqlBLTPortal.portal_text;
if object_id('SqlBLTPortal.portal_plan', 'P') is not null drop procedure SqlBLTPortal.portal_plan;
if object_id('SqlBLTPortal.portal_metrics', 'P') is not null drop procedure SqlBLTPortal.portal_metrics;
if object_id('SqlBLTPortal.portal_capture', 'P') is not null drop procedure SqlBLTPortal.portal_capture;
if object_id('SqlBLTPortal.portal_qplan_warnings', 'P') is not null drop procedure SqlBLTPortal.portal_qplan_warnings;
if object_id('SqlBLTPortal.portal_version', 'P') is not null drop procedure SqlBLTPortal.portal_version;
if type_id('SqlBLTPortal.portal_ids') is not null drop type SqlBLTPortal.portal_ids;
if type_id('SqlBLTPortal.portal_metric_keys') is not null drop type SqlBLTPortal.portal_metric_keys;
if type_id('SqlBLTPortal.portal_text_filters') is not null drop type SqlBLTPortal.portal_text_filters;
go
create type SqlBLTPortal.portal_ids as table (id int not null primary key);
go
create type SqlBLTPortal.portal_metric_keys as table (metric_id int not null, scope_id int not null, primary key (metric_id, scope_id));
go
/* The filters on the text of a statement: txt at the start of (op starts), within (contains) or at the end of (ends) the text;
   exclude 1 = the statements that match are left out. */
create type SqlBLTPortal.portal_text_filters as table (seq tinyint not null primary key, op varchar(8) not null, txt nvarchar(200) not null, exclude bit not null);
go
/* SqlBLTPortal.portal_version
   The version of the report procedures and their count, the SqlBLT version installed (SqlBLT.config_version, else the latest the
   collector logged), and whether the database holds the aggregate set 1917 with the child wait measures. */
create procedure SqlBLTPortal.portal_version
as
begin
set nocount on;
declare @sqlblt char(13);
select top (1) @sqlblt = version from SqlBLT.config_version order by installed desc, version desc;
if @sqlblt is null select @sqlblt = max(version) from SqlBLT.log_capture;
select version = '20261130.1.2', procedures = (select count(*) from sys.objects where schema_id = schema_id('SqlBLTPortal') and name like 'portal[_]%' and type = 'P')
     , sqlblt_version = rtrim(@sqlblt)
     , aggregation = case when exists (select 1 from SqlBLT.agg_set where set_id = 1917 and enabled = 1) then 1 else 0 end;
end
go
/* SqlBLTPortal.portal_capture
   One row: the polls held (SqlBLT.log_capture), the SqlBLT version, the range the aggregate set 1917 covers at each grain, and the
   requests catalogued. */
create procedure SqlBLTPortal.portal_capture
as
begin
set nocount on;
declare @sqlblt char(13);
select top (1) @sqlblt = version from SqlBLT.config_version order by installed desc, version desc;
if @sqlblt is null select @sqlblt = max(version) from SqlBLT.log_capture;
select capture_from = (select min([now]) from SqlBLT.log_capture), capture_to = (select max([now]) from SqlBLT.log_capture), polls = (select count(*) from SqlBLT.log_capture)
     , versions = ltrim((select distinct ' ' + rtrim(version) from SqlBLT.log_capture for xml path(''))), sqlblt_version = rtrim(@sqlblt)
     , server_name = convert(nvarchar(256), @@servername)
     , minute_from = (select min(agg_time) from SqlBLT.agg_minute where set_id = 1917), minute_to = (select max(agg_time) from SqlBLT.agg_minute where set_id = 1917)
     , hour_from = (select min(agg_time) from SqlBLT.agg_hour where set_id = 1917), hour_to = (select max(agg_time) from SqlBLT.agg_hour where set_id = 1917)
     , day_from = (select min(agg_time) from SqlBLT.agg_day where set_id = 1917), day_to = (select max(agg_time) from SqlBLT.agg_day where set_id = 1917)
     , requests = (select count(*) from SqlBLT.ref_request where request_id > 0), rows_hour = (select count(*) from SqlBLT.agg_hour where set_id = 1917)
     , aggregated_to = (select max(polls_to) from SqlBLT.log_aggregate where outcome = 'completed');
end
go
/* SqlBLTPortal.portal_names
   The values of the filter dimensions seen in the hour buckets of the range: (kind, id, name, requests, samples), kinds
   blt, database, application, host, login, wait_type, resource_type. An unknown value (key -1) is named (none). */
create procedure SqlBLTPortal.portal_names @From datetime = null, @To datetime = null
as
begin
set nocount on;
if @From is null select @From = min(agg_time) from SqlBLT.agg_hour where set_id = 1917;
if @To is null select @To = max(agg_time) from SqlBLT.agg_hour where set_id = 1917;
select a.blt, a.database_id, a.program_name_id, a.host_name_id, a.login_name_id, a.wait_type_id, a.resource_type_id, a.request_id, a.samples
into   #a
from   SqlBLT.agg_hour a
where  a.set_id = 1917 and a.agg_time >= dateadd(hour, datediff(hour, 0, @From), 0) and a.agg_time <= @To;
select kind, id, name = isnull(v.bpat_value, N'(none)'), requests, samples
from   (
        select kind = 'database', id = database_id, requests = count(distinct request_id), samples = sum(samples) from #a group by database_id
        union all select 'application', program_name_id, count(distinct request_id), sum(samples) from #a group by program_name_id
        union all select 'host', host_name_id, count(distinct request_id), sum(samples) from #a group by host_name_id
        union all select 'login', login_name_id, count(distinct request_id), sum(samples) from #a group by login_name_id
        union all select 'wait_type', wait_type_id, count(distinct request_id), sum(samples) from #a group by wait_type_id
        union all select 'resource_type', resource_type_id, count(distinct request_id), sum(samples) from #a group by resource_type_id
       ) x
left join SqlBLT.ref_value v on v.bpat_value_id = x.id
union all
select 'blt', case blt when 'B' then 1 when 'T' then 2 else 3 end, case blt when 'B' then N'Blocked' when 'T' then N'Top Blockers' else N'Long Running' end, count(distinct request_id), sum(samples)
from   #a group by blt
order by kind, requests desc, samples desc;
end
go
/* SqlBLTPortal.portal_statement
   One statement in a range. Result set 1: its text (the parsed template when held) and its totals in the range, child waits
   included. 2: the requests that ran it in the range, at most @Top by wait, with their roles, samples, observed time, wait,
   child waits and session names (the names of the request's first row in the range). */
create procedure SqlBLTPortal.portal_statement @SqlTextId int, @From datetime = null, @To datetime = null, @Top int = 200
as
begin
set nocount on;
if @From is null select @From = min(agg_time) from SqlBLT.agg_hour where set_id = 1917;
if @To is null select @To = max(agg_time) from SqlBLT.agg_hour where set_id = 1917;
select a.request_id, a.blt, a.database_id, a.program_name_id, a.host_name_id, a.login_name_id, a.agg_time, a.samples, a.session_seconds, a.wait_ms, a.wait_ms_max, a.elapsed_ms_max, a.cpu_ms, a.logical_reads, a.child_wait_ms, a.child_wait_ms_max
into   #a
from   SqlBLT.agg_hour a
where  a.set_id = 1917 and a.sqltextid = @SqlTextId and a.agg_time >= dateadd(hour, datediff(hour, 0, @From), 0) and a.agg_time <= @To;
select s.sqltextid, text = convert(nvarchar(max), decompress(isnull(s.sqltext_parsed, s.sqltext_unparsed))), text_leading = s.sqltextleading
     , requests = (select count(distinct request_id) from #a), samples = (select isnull(sum(samples), 0) from #a), observed_s = (select isnull(sum(session_seconds), 0) from #a), wait_ms = (select isnull(sum(wait_ms), 0) from #a)
     , child_wait_ms = (select isnull(sum(child_wait_ms), 0) from #a), child_wait_ms_max = (select isnull(max(child_wait_ms_max), 0) from #a)
     , first_hour = (select min(agg_time) from #a), last_hour = (select max(agg_time) from #a)
from   SqlBLT.ref_sqltext s
where  s.sqltextid = @SqlTextId;
select top (@Top) x.request_id, request = convert(nvarchar(10), r.session_id) + N' @ ' + isnull(convert(nvarchar(23), r.last_req_start, 121), N'?'), session_id = r.session_id, request_start = r.last_req_start, r.first_now, r.last_now
     , roles = x.roles, x.samples, x.observed_s, x.wait_ms, x.wait_ms_max, x.elapsed_ms_max, x.child_wait_ms, x.child_wait_ms_max, x.cpu_ms, x.logical_reads
     , [database] = d.bpat_value, application = p.bpat_value, host = h.bpat_value, login = l.bpat_value
from   (
        select request_id, samples = sum(samples), observed_s = sum(session_seconds), wait_ms = sum(wait_ms), wait_ms_max = max(wait_ms_max), elapsed_ms_max = max(elapsed_ms_max), cpu_ms = sum(cpu_ms), logical_reads = sum(logical_reads)
             , child_wait_ms = sum(child_wait_ms), child_wait_ms_max = max(child_wait_ms_max)
             , roles = max(case when blt = 'B' then 'B' else '' end) + max(case when blt = 'T' then 'T' else '' end) + max(case when blt = 'L' then 'L' else '' end)
             , database_id = max(database_id), program_name_id = max(program_name_id), host_name_id = max(host_name_id), login_name_id = max(login_name_id)
        from   #a group by request_id
       ) x
left join SqlBLT.ref_request r on r.request_id = x.request_id
left join SqlBLT.ref_value d on d.bpat_value_id = x.database_id
left join SqlBLT.ref_value p on p.bpat_value_id = x.program_name_id
left join SqlBLT.ref_value h on h.bpat_value_id = x.host_name_id
left join SqlBLT.ref_value l on l.bpat_value_id = x.login_name_id
order by x.wait_ms desc, x.child_wait_ms desc, x.observed_s desc;
end
go
/* SqlBLTPortal.portal_request
   One request. Result set 1: its catalogue row, its last statement's text (the parsed template when held) and leading text.
   2: its roles in the aggregates (blt, samples, observed seconds, wait, child waits, maxima). 3: its samples while
   SqlBLT.session_base holds them (at most @MaxSamples, in time order) with names, the request and session statuses, the poll's
   window (SqlBLT.log_capture.window_ms), the increments of the poll (wait, cpu, logical and physical reads, writes, child waits)
   and the statement and plan ids: the strips, sparklines and statement band of the Timeline detail. */
create procedure SqlBLTPortal.portal_request @RequestId int, @MaxSamples int = 2000
as
begin
set nocount on;
select r.request_id, r.session_id, last_req_start_time = r.last_req_start, r.first_now, r.last_now, r.sqltextid_first, r.sqltextid_last, r.qplanid_last
     , request = convert(nvarchar(10), r.session_id) + N' @ ' + isnull(convert(nvarchar(23), r.last_req_start, 121), N'?')
     , text = convert(nvarchar(max), decompress(isnull(t.sqltext_parsed, t.sqltext_unparsed))), text_leading = t.sqltextleading
     , text_first_leading = tf.sqltextleading
from   SqlBLT.ref_request r
left join SqlBLT.ref_sqltext t on t.sqltextid = r.sqltextid_last
left join SqlBLT.ref_sqltext tf on tf.sqltextid = r.sqltextid_first
where  r.request_id = @RequestId;
select blt, samples = sum(samples), polls_present = sum(polls_present), observed_s = sum(session_seconds), wait_ms = sum(wait_ms), wait_ms_max = max(wait_ms_max), elapsed_ms_max = max(elapsed_ms_max)
     , child_wait_ms = sum(child_wait_ms), child_wait_ms_max = max(child_wait_ms_max), cpu_ms = sum(cpu_ms), logical_reads = sum(logical_reads)
     , first_hour = min(agg_time), last_hour = max(agg_time)
from   SqlBLT.agg_hour where set_id = 1917 and request_id = @RequestId group by blt order by blt;
select top (@MaxSamples) b.[now], b.BLT, b.session_id, b.blocked, b.topblock, status = s1.bpat_value, session_status = s2.bpat_value, command = s3.bpat_value, wait_type = w.bpat_value, b.wait_time_ms, b.req_wait_ms_inc, b.elapsed_ms, b.child_wait_ms, b.child_wait_ms_inc
     , [database] = d.bpat_value, application = p.bpat_value, host = h.bpat_value, login = l.bpat_value, resource_type = rt.bpat_value
     , [object] = stuff(isnull(N'.' + o7.bpat_value, N'') + isnull(N'.' + o8.bpat_value, N'') + isnull(N'.' + o9.bpat_value, N''), 1, 1, N'')
     , b.open_trans, b.req_cpu_ms_inc, b.req_logical_reads_inc, b.req_phys_reads_inc, b.req_writes_inc, b.sqltextid, b.qplanid, text_leading = t.sqltextleading, window_ms = g.window_ms
from   SqlBLT.ref_request r
join   SqlBLT.session_base b on b.session_id = r.session_id and (b.last_req_start_time = r.last_req_start or (b.last_req_start_time is null and r.last_req_start is null)) and b.[now] between r.first_now and r.last_now
left join SqlBLT.ref_value s1 on s1.bpat_value_id = b.req_status_id
left join SqlBLT.ref_value s2 on s2.bpat_value_id = b.session_status_id
left join SqlBLT.ref_value s3 on s3.bpat_value_id = b.command_id
left join SqlBLT.ref_value w on w.bpat_value_id = b.wait_type_id
left join SqlBLT.ref_value d on d.bpat_value_id = b.conn_db_id
left join SqlBLT.ref_value p on p.bpat_value_id = b.program_name_id
left join SqlBLT.ref_value h on h.bpat_value_id = b.host_name_id
left join SqlBLT.ref_value l on l.bpat_value_id = b.login_name_id
left join SqlBLT.ref_value rt on rt.bpat_value_id = b.resource_type_id
left join SqlBLT.ref_value o7 on o7.bpat_value_id = b.wait_dbname_id
left join SqlBLT.ref_value o8 on o8.bpat_value_id = b.wait_schname_id
left join SqlBLT.ref_value o9 on o9.bpat_value_id = b.wait_objname_id
left join SqlBLT.ref_sqltext t on t.sqltextid = b.sqltextid
left join SqlBLT.log_capture g on g.[now] = b.[now]
where  r.request_id = @RequestId
order by b.[now], b.BLT;
end
go
/* SqlBLTPortal.portal_text
   One statement's text: the parsed template when held, else the raw text, with its leading text and which of the two. */
create procedure SqlBLTPortal.portal_text @SqlTextId int
as
begin
set nocount on;
select sqltextid, text = convert(nvarchar(max), decompress(isnull(sqltext_parsed, sqltext_unparsed))), text_leading = sqltextleading
     , source = case when sqltext_parsed is not null then 'template' else 'raw' end
from   SqlBLT.ref_sqltext where sqltextid = @SqlTextId;
end
go
/* SqlBLTPortal.portal_plan
   One query plan: its showplan XML, the raw plan when held (qplan_unparsed: the first plan that produced the template, with its
   estimates), else the parsed template (qplan_parsed: estimates set to 0, literals masked), and which of the two. */
create procedure SqlBLTPortal.portal_plan @QPlanId int
as
begin
set nocount on;
select qplanid, source = case when qplan_unparsed is not null then 'raw' else 'template' end
     , plan_xml = convert(nvarchar(max), decompress(isnull(qplan_unparsed, qplan_parsed)))
from   SqlBLT.ref_qplan where qplanid = @QPlanId;
end
go
/* SqlBLTPortal.portal_metrics
   The metrics band of the reports. Result set 1: the dictionary SqlBLT.metric (metric_id, name,
   category, kind G gauge | D delta | A average, unit, per_database, enabled = collected, shown = in the default band, sort_order,
   description); 2: the scopes of the per-database metrics (SqlBLT.metric_scope: the database id and name); 3: the series of
   @Keys (metric_id, scope_id; scope_id -1 = every scope of the metric summed) at @Grain (base = the runs of SqlBLT.metric_base,
   minute | hour | day = the aggregates) within @From..@To: t, samples, seconds, value_sum, value_min, value_max. A delta's rate
   is value_sum / seconds (ms of wait per second, counts per second, MB per second); a gauge's or an average's mean is
   value_sum / samples. Without keys or a range, the series are empty. The series statement is compiled at every call: the plan
   that suits one window and number of keys is slow for another. At the minute, hour and day grains the keys with a scope are
   joined by metric and scope and the keys with scope -1 by metric alone, so that both seek the aggregate tables by their key
   (metric, scope, time). */
create procedure SqlBLTPortal.portal_metrics @From datetime = null, @To datetime = null, @Grain varchar(6) = 'minute', @Keys SqlBLTPortal.portal_metric_keys readonly
as
begin
set nocount on;
select metric_id, name, category, kind, unit, per_database, enabled, shown, sort_order, description from SqlBLT.metric order by sort_order, metric_id;
select scope_id, name from SqlBLT.metric_scope where scope_id <> 0 order by name;
if @From is null or @To is null or not exists (select 1 from @Keys)
begin
select metric_id = convert(smallint, null), scope_id = convert(int, null), t = convert(datetime, null), samples = convert(int, null), seconds = convert(int, null), value_sum = convert(float, null), value_min = convert(float, null), value_max = convert(float, null) where 1 = 0;
return;
end
if @Grain = 'base'
select b.metric_id, k.scope_id, t = b.[now], samples = count(*), seconds = max(b.seconds), value_sum = sum(b.value), value_min = min(b.value), value_max = max(b.value)
from   SqlBLT.metric_base b join @Keys k on k.metric_id = b.metric_id and (k.scope_id = b.scope_id or k.scope_id = -1)
where  b.[now] >= @From and b.[now] <= @To group by b.metric_id, k.scope_id, b.[now] order by b.metric_id, k.scope_id, b.[now] option (recompile);
else if @Grain = 'hour'
select x.metric_id, x.scope_id, t = x.agg_time, samples = max(x.samples), seconds = max(x.seconds), value_sum = sum(x.value_sum), value_min = sum(x.value_min), value_max = sum(x.value_max)
from  (select m.metric_id, k.scope_id, m.agg_time, m.samples, m.seconds, m.value_sum, m.value_min, m.value_max
       from   @Keys k join SqlBLT.metric_hour m on m.metric_id = k.metric_id and m.scope_id = k.scope_id where k.scope_id <> -1 and m.agg_time >= @From and m.agg_time <= @To
       union all
       select m.metric_id, k.scope_id, m.agg_time, m.samples, m.seconds, m.value_sum, m.value_min, m.value_max
       from   @Keys k join SqlBLT.metric_hour m on m.metric_id = k.metric_id where k.scope_id = -1 and m.agg_time >= @From and m.agg_time <= @To) x
group by x.metric_id, x.scope_id, x.agg_time order by x.metric_id, x.scope_id, x.agg_time option (recompile);
else if @Grain = 'day'
select x.metric_id, x.scope_id, t = x.agg_time, samples = max(x.samples), seconds = max(x.seconds), value_sum = sum(x.value_sum), value_min = sum(x.value_min), value_max = sum(x.value_max)
from  (select m.metric_id, k.scope_id, m.agg_time, m.samples, m.seconds, m.value_sum, m.value_min, m.value_max
       from   @Keys k join SqlBLT.metric_day m on m.metric_id = k.metric_id and m.scope_id = k.scope_id where k.scope_id <> -1 and m.agg_time >= @From and m.agg_time <= @To
       union all
       select m.metric_id, k.scope_id, m.agg_time, m.samples, m.seconds, m.value_sum, m.value_min, m.value_max
       from   @Keys k join SqlBLT.metric_day m on m.metric_id = k.metric_id where k.scope_id = -1 and m.agg_time >= @From and m.agg_time <= @To) x
group by x.metric_id, x.scope_id, x.agg_time order by x.metric_id, x.scope_id, x.agg_time option (recompile);
else
select x.metric_id, x.scope_id, t = x.agg_time, samples = max(x.samples), seconds = max(x.seconds), value_sum = sum(x.value_sum), value_min = sum(x.value_min), value_max = sum(x.value_max)
from  (select m.metric_id, k.scope_id, m.agg_time, m.samples, m.seconds, m.value_sum, m.value_min, m.value_max
       from   @Keys k join SqlBLT.metric_minute m on m.metric_id = k.metric_id and m.scope_id = k.scope_id where k.scope_id <> -1 and m.agg_time >= @From and m.agg_time <= @To
       union all
       select m.metric_id, k.scope_id, m.agg_time, m.samples, m.seconds, m.value_sum, m.value_min, m.value_max
       from   @Keys k join SqlBLT.metric_minute m on m.metric_id = k.metric_id where k.scope_id = -1 and m.agg_time >= @From and m.agg_time <= @To) x
group by x.metric_id, x.scope_id, x.agg_time order by x.metric_id, x.scope_id, x.agg_time option (recompile);
end
go
/* SqlBLTPortal.portal_report
   The report. Rows of the aggregate set 1917 at @Grain within @From..@To, filtered by role (@BLT: the letters kept of
   B, T, L), by the id lists (each with its exclude flag; an empty list is no filter; @Statements holds sqltextids), by
   the text of the statement (@TextFilters: up to ten filters, all of which must hold: each is a text at the start of, within
   or at the end of the statement's text, and with exclude = 1 the statements it matches are left out; the comparison ignores
   case, takes a line break or a tab for a space and, at the start and the end, ignores spaces), by
   hour of day (@HoursMode all | include | exclude of @HourFrom..@HourTo, on the bucket's start, overnight ranges
   allowed, ignored at day grain) and by weekday (@Weekdays: bits 1 Sunday, 2 Monday ... 64 Saturday), are grouped by
   the dimensions split on. The measure is @Measure: wait = the request wait increments (wait_ms), elapsed = the observed
   time (session_seconds * 1000), child = the wait of the requests blocked under the request (child_wait_ms), all in ms.
   A row's requests are its (request, statement) pairs: total is their sum, avg, min and max are over their totals.
   Result set 1: the top @Top rows ordered by @Aggregate (total | avg | min | max) @Descending, with rank, the keys and
   names of the dimensions split on (the others -1 / null; a statement row carries its leading text), requests, buckets,
   samples, observed_s, total, avg, min, max, and the other measures.
   Result set 2: (rank, agg_time, value, samples) per bucket of each top row, for the chart.
   Result set 3: one row with the totals of the filtered rows: requests, samples, buckets, total, first and last bucket.
   Result set 4: the missing index recommendations of SQL Server for the statements of the top rows, found within the range
   (SqlBLT.ref_query_missing_index, SqlBLT.ref_missing_index): per statement and index the table, the three column lists,
   avg_user_impact, user_seeks, user_scans, avg_total_user_cost, first_seen, last_seen and the number of queries.
   Result set 5: the attributes of the query plans of the statements of the top rows, found within the range
   (SqlBLT.ref_query_qplan_attribute, SqlBLT.ref_qplan_attribute and its lists): one row per statement, combination of
   attributes and warning of the query optimizer, a combination without a warning being one row with warning null. A row
   has the combination (qplanid, qplan_att_id, first_seen, last_seen, use_plan, plan_guide_db, plan_guide_name,
   non_parallel_plan_reason, ce_model_version, optm_early_abort_reason) and the warning: warning (PlanAffectingConvert,
   ColumnsWithNoStatistics, UnmatchedIndexes or NoJoinPredicate), convert_issue, to_type, database, schema, table, column,
   index, expression, and joins (the number of joins without a join predicate). */
create procedure SqlBLTPortal.portal_report
   @From datetime, @To datetime, @Grain varchar(6) = 'hour', @Top int = 10, @Measure varchar(7) = 'wait', @Aggregate varchar(5) = 'total', @Descending bit = 1
 , @SplitStatement bit = 1, @SplitBLT bit = 1, @SplitDatabase bit = 0, @SplitApplication bit = 0, @SplitHost bit = 0, @SplitLogin bit = 0, @SplitWaitType bit = 0, @SplitResourceType bit = 0
 , @BLT varchar(3) = 'BTL'
 , @Statements SqlBLTPortal.portal_ids readonly, @StatementsExclude bit = 0
 , @Databases SqlBLTPortal.portal_ids readonly, @DatabasesExclude bit = 0
 , @Applications SqlBLTPortal.portal_ids readonly, @ApplicationsExclude bit = 0
 , @Hosts SqlBLTPortal.portal_ids readonly, @HostsExclude bit = 0
 , @Logins SqlBLTPortal.portal_ids readonly, @LoginsExclude bit = 0
 , @WaitTypes SqlBLTPortal.portal_ids readonly, @WaitTypesExclude bit = 0
 , @ResourceTypes SqlBLTPortal.portal_ids readonly, @ResourceTypesExclude bit = 0
 , @HoursMode varchar(7) = 'all', @HourFrom time = null, @HourTo time = null, @Weekdays tinyint = 127
 , @TextFilters SqlBLTPortal.portal_text_filters readonly
as
begin
set nocount on;
if @Grain not in ('minute', 'hour', 'day') or @Measure not in ('wait', 'elapsed', 'child') or @Aggregate not in ('total', 'avg', 'min', 'max') or isnull(@HoursMode, '') not in ('all', 'include', 'exclude')
begin
   raiserror('SqlBLTPortal.portal_report: @Grain takes minute, hour or day; @Measure wait, elapsed or child; @Aggregate total, avg, min or max; @HoursMode all, include or exclude', 16, 1);
   return;
end
if @From is null or @To is null or @To < @From begin raiserror('SqlBLTPortal.portal_report: @From and @To are required, @To not before @From', 16, 1); return; end
set @Top = case when isnull(@Top, 10) < 1 then 1 when @Top > 1000 then 1000 else @Top end;
set @BLT = isnull(@BLT, 'BTL'); set @Weekdays = isnull(@Weekdays, 127);
declare @nStmt int = (select count(*) from @Statements), @nDb int = (select count(*) from @Databases), @nApp int = (select count(*) from @Applications), @nHost int = (select count(*) from @Hosts)
      , @nLogin int = (select count(*) from @Logins), @nWait int = (select count(*) from @WaitTypes), @nRt int = (select count(*) from @ResourceTypes)
      , @hours bit = case when @HoursMode in ('include', 'exclude') and @HourFrom is not null and @HourTo is not null and @Grain <> 'day' then 1 else 0 end
      , @fromMinute datetime = dateadd(minute, datediff(minute, 0, @From), 0), @fromHour datetime = dateadd(hour, datediff(hour, 0, @From), 0), @fromDay datetime = convert(datetime, convert(date, @From));
/* the statements whose text passes @TextFilters: every filter must hold. The whole text is read only where the leading 2,048
   characters may not be all of it */
declare @nText int = (select count(*) from @TextFilters), @nTextKeep int = (select count(*) from @TextFilters where exclude = 0)
      , @textWhole bit = case when exists (select 1 from @TextFilters where op <> 'starts') then 1 else 0 end;
if @nText > 10 or exists (select 1 from @TextFilters where op not in ('starts', 'contains', 'ends') or txt = N'')
begin raiserror('SqlBLTPortal.portal_report: @TextFilters takes up to ten filters, each with op starts, contains or ends and a text', 16, 1); return; end
create table #sok (sqltextid int not null primary key);
if @nText > 0
   insert #sok (sqltextid)
   select s.sqltextid
   from   SqlBLT.ref_sqltext s
   cross apply (select t = replace(replace(replace(replace(case when @textWhole = 1 and datalength(s.sqltextleading) >= 4096 then convert(nvarchar(max), decompress(isnull(s.sqltext_parsed, s.sqltext_unparsed))) else convert(nvarchar(max), isnull(s.sqltextleading, N'')) end, nchar(13) + nchar(10), N' '), nchar(13), N' '), nchar(10), N' '), nchar(9), N' ') collate Latin1_General_100_CI_AS) x
   where  not exists (select 1 from @TextFilters f
                      cross apply (select p = replace(replace(replace(replace(f.txt, N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') collate Latin1_General_100_CI_AS) e
                      where  f.exclude = case when (f.op = 'starts' and ltrim(x.t) like e.p + N'%' escape N'\') or (f.op = 'contains' and x.t like N'%' + e.p + N'%' escape N'\') or (f.op = 'ends' and rtrim(x.t) like N'%' + e.p escape N'\') then 1 else 0 end)
   option (recompile);
/* the filtered rows of the set at the grain */
select a.agg_time, a.request_id, a.sqltextid, a.blt, a.database_id, a.program_name_id, a.host_name_id, a.login_name_id, a.wait_type_id, a.resource_type_id
     , a.samples, a.polls_present, a.session_seconds, a.wait_ms, a.wait_ms_max, a.elapsed_ms_max, a.cpu_ms, a.logical_reads, a.child_wait_ms, a.child_wait_ms_max
     , v = case when @Measure = 'wait' then a.wait_ms when @Measure = 'child' then a.child_wait_ms else a.session_seconds * 1000 end
into   #f
from   (
        select agg_time, request_id, sqltextid, blt, database_id, program_name_id, host_name_id, login_name_id, wait_type_id, resource_type_id, samples, polls_present, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, child_wait_ms, child_wait_ms_max
        from   SqlBLT.agg_minute where @Grain = 'minute' and set_id = 1917 and agg_time >= @fromMinute and agg_time <= @To
        union all
        select agg_time, request_id, sqltextid, blt, database_id, program_name_id, host_name_id, login_name_id, wait_type_id, resource_type_id, samples, polls_present, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, child_wait_ms, child_wait_ms_max
        from   SqlBLT.agg_hour where @Grain = 'hour' and set_id = 1917 and agg_time >= @fromHour and agg_time <= @To
        union all
        select agg_time, request_id, sqltextid, blt, database_id, program_name_id, host_name_id, login_name_id, wait_type_id, resource_type_id, samples, polls_present, session_seconds, wait_ms, wait_ms_max, elapsed_ms_max, cpu_ms, logical_reads, child_wait_ms, child_wait_ms_max
        from   SqlBLT.agg_day where @Grain = 'day' and set_id = 1917 and agg_time >= @fromDay and agg_time <= @To
       ) a
cross apply (select t = convert(time, a.agg_time), wd = power(2, datediff(day, '19000107', a.agg_time) % 7)) c
cross apply (select in_hours = case when @hours = 0 then 1 when @HourFrom <= @HourTo then case when c.t >= @HourFrom and c.t < @HourTo then 1 else 0 end else case when c.t >= @HourFrom or c.t < @HourTo then 1 else 0 end end) h
where  charindex(a.blt, @BLT) > 0
  and  (@Weekdays = 127 or (@Weekdays & c.wd) > 0)
  and  (@hours = 0 or (@HoursMode = 'include' and h.in_hours = 1) or (@HoursMode = 'exclude' and h.in_hours = 0))
  and  (@nStmt = 0 or (@StatementsExclude = 0 and exists (select 1 from @Statements i where i.id = a.sqltextid)) or (@StatementsExclude = 1 and not exists (select 1 from @Statements i where i.id = a.sqltextid)))
  and  (@nText = 0 or exists (select 1 from #sok k where k.sqltextid = a.sqltextid) or (@nTextKeep = 0 and not exists (select 1 from SqlBLT.ref_sqltext s where s.sqltextid = a.sqltextid)))
  and  (@nDb = 0 or (@DatabasesExclude = 0 and exists (select 1 from @Databases i where i.id = a.database_id)) or (@DatabasesExclude = 1 and not exists (select 1 from @Databases i where i.id = a.database_id)))
  and  (@nApp = 0 or (@ApplicationsExclude = 0 and exists (select 1 from @Applications i where i.id = a.program_name_id)) or (@ApplicationsExclude = 1 and not exists (select 1 from @Applications i where i.id = a.program_name_id)))
  and  (@nHost = 0 or (@HostsExclude = 0 and exists (select 1 from @Hosts i where i.id = a.host_name_id)) or (@HostsExclude = 1 and not exists (select 1 from @Hosts i where i.id = a.host_name_id)))
  and  (@nLogin = 0 or (@LoginsExclude = 0 and exists (select 1 from @Logins i where i.id = a.login_name_id)) or (@LoginsExclude = 1 and not exists (select 1 from @Logins i where i.id = a.login_name_id)))
  and  (@nWait = 0 or (@WaitTypesExclude = 0 and exists (select 1 from @WaitTypes i where i.id = a.wait_type_id)) or (@WaitTypesExclude = 1 and not exists (select 1 from @WaitTypes i where i.id = a.wait_type_id)))
  and  (@nRt = 0 or (@ResourceTypesExclude = 0 and exists (select 1 from @ResourceTypes i where i.id = a.resource_type_id)) or (@ResourceTypesExclude = 1 and not exists (select 1 from @ResourceTypes i where i.id = a.resource_type_id)))
option (recompile);
/* per group, request-and-statement pair and bucket; then per group and pair; then per group */
select k_stmt = case when @SplitStatement = 1 then sqltextid else -1 end, k_blt = case when @SplitBLT = 1 then blt else '-' end
     , k_db = case when @SplitDatabase = 1 then database_id else -1 end, k_app = case when @SplitApplication = 1 then program_name_id else -1 end
     , k_host = case when @SplitHost = 1 then host_name_id else -1 end, k_login = case when @SplitLogin = 1 then login_name_id else -1 end
     , k_wait = case when @SplitWaitType = 1 then wait_type_id else -1 end, k_rt = case when @SplitResourceType = 1 then resource_type_id else -1 end
     , request_id, sqltextid, agg_time
     , v = sum(v), samples = sum(samples), session_seconds = sum(session_seconds), wait_ms = sum(wait_ms), wait_ms_max = max(wait_ms_max), elapsed_ms_max = max(elapsed_ms_max), cpu_ms = sum(cpu_ms), logical_reads = sum(logical_reads)
     , child_wait_ms = sum(child_wait_ms), child_wait_ms_max = max(child_wait_ms_max)
into   #rb
from   #f
group by case when @SplitStatement = 1 then sqltextid else -1 end, case when @SplitBLT = 1 then blt else '-' end, case when @SplitDatabase = 1 then database_id else -1 end, case when @SplitApplication = 1 then program_name_id else -1 end
     , case when @SplitHost = 1 then host_name_id else -1 end, case when @SplitLogin = 1 then login_name_id else -1 end, case when @SplitWaitType = 1 then wait_type_id else -1 end, case when @SplitResourceType = 1 then resource_type_id else -1 end
     , request_id, sqltextid, agg_time;
select k_stmt, k_blt, k_db, k_app, k_host, k_login, k_wait, k_rt, request_id, sqltextid
     , v = sum(v), samples = sum(samples), session_seconds = sum(session_seconds), wait_ms = sum(wait_ms), wait_ms_max = max(wait_ms_max), elapsed_ms_max = max(elapsed_ms_max), cpu_ms = sum(cpu_ms), logical_reads = sum(logical_reads)
     , child_wait_ms = sum(child_wait_ms), child_wait_ms_max = max(child_wait_ms_max)
into   #rq
from   #rb
group by k_stmt, k_blt, k_db, k_app, k_host, k_login, k_wait, k_rt, request_id, sqltextid;
select k_stmt, k_blt, k_db, k_app, k_host, k_login, k_wait, k_rt
     , requests = count(*), statements = count(distinct sqltextid), total = sum(v), avg_ = sum(v) / count(*), min_ = min(v), max_ = max(v)
     , samples = sum(samples), session_seconds = sum(session_seconds), wait_ms = sum(wait_ms), wait_ms_max = max(wait_ms_max), elapsed_ms_max = max(elapsed_ms_max), cpu_ms = sum(cpu_ms), logical_reads = sum(logical_reads)
     , child_wait_ms = sum(child_wait_ms), child_wait_ms_max = max(child_wait_ms_max)
into   #rows
from   #rq
group by k_stmt, k_blt, k_db, k_app, k_host, k_login, k_wait, k_rt;
/* the top rows */
select top (@Top) rank = row_number() over (order by case when @Descending = 1 then x.val end desc, case when @Descending = 0 then x.val end, x.total desc, x.k_stmt, x.k_blt, x.k_db, x.k_app, x.k_host, x.k_login, x.k_wait, x.k_rt)
     , x.k_stmt, x.k_blt, x.k_db, x.k_app, x.k_host, x.k_login, x.k_wait, x.k_rt, x.requests, x.statements, x.total, x.avg_, x.min_, x.max_, x.samples, x.session_seconds, x.wait_ms, x.wait_ms_max, x.elapsed_ms_max, x.cpu_ms, x.logical_reads, x.child_wait_ms, x.child_wait_ms_max
into   #top
from   (select *, val = case @Aggregate when 'total' then total when 'avg' then avg_ when 'min' then min_ else max_ end from #rows) x
order by rank;
select t.rank
     , sqltextid = t.k_stmt, text_leading = s.sqltextleading
     , blt = t.k_blt, blt_name = case t.k_blt when 'B' then N'Blocked' when 'T' then N'Top Blockers' when 'L' then N'Long Running' end
     , database_id = t.k_db, [database] = d.bpat_value, application_id = t.k_app, application = p.bpat_value, host_id = t.k_host, host = h.bpat_value, login_id = t.k_login, login = l.bpat_value
     , wait_type_id = t.k_wait, wait_type = w.bpat_value, resource_type_id = t.k_rt, resource_type = rt.bpat_value
     , t.requests, t.statements, buckets = (select count(distinct b.agg_time) from #rb b where b.k_stmt = t.k_stmt and b.k_blt = t.k_blt and b.k_db = t.k_db and b.k_app = t.k_app and b.k_host = t.k_host and b.k_login = t.k_login and b.k_wait = t.k_wait and b.k_rt = t.k_rt)
     , t.samples, observed_s = t.session_seconds, total = t.total, avg = t.avg_, min = t.min_, max = t.max_
     , t.wait_ms, t.wait_ms_max, t.elapsed_ms_max, t.child_wait_ms, t.child_wait_ms_max, t.cpu_ms, t.logical_reads
from   #top t
left join SqlBLT.ref_sqltext s on s.sqltextid = t.k_stmt
left join SqlBLT.ref_value d on d.bpat_value_id = t.k_db
left join SqlBLT.ref_value p on p.bpat_value_id = t.k_app
left join SqlBLT.ref_value h on h.bpat_value_id = t.k_host
left join SqlBLT.ref_value l on l.bpat_value_id = t.k_login
left join SqlBLT.ref_value w on w.bpat_value_id = t.k_wait
left join SqlBLT.ref_value rt on rt.bpat_value_id = t.k_rt
order by t.rank;
/* the series of the top rows */
select t.rank, b.agg_time, value = sum(b.v), samples = sum(b.samples)
from   #top t
join   #rb b on b.k_stmt = t.k_stmt and b.k_blt = t.k_blt and b.k_db = t.k_db and b.k_app = t.k_app and b.k_host = t.k_host and b.k_login = t.k_login and b.k_wait = t.k_wait and b.k_rt = t.k_rt
group by t.rank, b.agg_time
order by t.rank, b.agg_time;
/* the totals of the filtered rows */
select requests = count(distinct request_id), statements = count(distinct sqltextid), samples = sum(samples), buckets = count(distinct agg_time), total = sum(v), observed_s = sum(session_seconds), wait_ms = sum(wait_ms), child_wait_ms = sum(child_wait_ms)
     , first_bucket = min(agg_time), last_bucket = max(agg_time), rows_ = (select count(*) from #rows), grain = @Grain, measure = @Measure
from   #f;
/* the missing index recommendations of the statements of the top rows */
select q.sqltextid, m.missing_index_id, [database] = m.dbname, [schema] = m.schname, [table] = m.objname, m.equality_columns, m.inequality_columns, m.included_columns
     , avg_user_impact = max(q.avg_user_impact), user_seeks = sum(q.user_seeks), user_scans = sum(q.user_scans), avg_total_user_cost = max(q.avg_total_user_cost)
     , first_seen = min(q.first_seen), last_seen = max(q.last_seen), queries = count(*)
from   (select distinct k_stmt from #top where k_stmt > 0) t
join   SqlBLT.ref_query_missing_index q on q.sqltextid = t.k_stmt
join   SqlBLT.ref_missing_index m on m.missing_index_id = q.missing_index_id
where  q.last_seen >= case @Grain when 'minute' then @fromMinute when 'hour' then @fromHour else @fromDay end and q.first_seen <= @To
group by q.sqltextid, m.missing_index_id, m.dbname, m.schname, m.objname, m.equality_columns, m.inequality_columns, m.included_columns
order by q.sqltextid, max(q.avg_user_impact) desc, m.missing_index_id;
/* the attributes of the plans of the statements of the top rows */
select q.sqltextid, a.qplanid, a.qplan_att_id, q.first_seen, q.last_seen, a.use_plan, plan_guide_db = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.plan_guide_db_id), plan_guide_name = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.plan_guide_name_id)
     , non_parallel_plan_reason = convert(varchar(80), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.non_parallel_plan_reason_id)), a.ce_model_version, optm_early_abort_reason = convert(varchar(30), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.optm_early_abort_reason_id))
     , w.warning, w.convert_issue, w.to_type, w.[database], w.[schema], w.[table], w.[column], w.[index], w.expression, w.joins
from   (select distinct k_stmt from #top where k_stmt > 0) t
join   SqlBLT.ref_query_qplan_attribute q on q.sqltextid = t.k_stmt
join   SqlBLT.ref_qplan_attribute a on a.qplan_att_id = q.qplan_att_id
outer apply (
       select warning = convert(varchar(30), 'PlanAffectingConvert'), convert_issue = convert(varchar(20), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = v.convert_issue_id)), to_type = convert(nvarchar(60), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = v.to_type_id))
            , [database] = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.dbname_id), [schema] = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.schname_id), [table] = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.objname_id), [column] = c.colname
            , [index] = convert(nvarchar(128), null), v.expression, joins = convert(smallint, null)
       from   SqlBLT.ref_qplan_att_convert x
       join   SqlBLT.ref_qplan_convert v on v.qplan_convert_id = x.qplan_convert_id
       left join SqlBLT.ref_qplan_column c on c.qplan_column_id = v.qplan_column_id
       where  x.qplan_att_id = a.qplan_att_id
       union all
       select 'ColumnsWithNoStatistics', null, null, (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.dbname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.schname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.objname_id), c.colname, null, null, null
       from   SqlBLT.ref_qplan_att_no_statistics x join SqlBLT.ref_qplan_column c on c.qplan_column_id = x.qplan_column_id
       where  x.qplan_att_id = a.qplan_att_id
       union all
       select 'UnmatchedIndexes', null, null, (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = i.dbname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = i.schname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = i.objname_id), null, i.indexname, null, null
       from   SqlBLT.ref_qplan_att_unmatched_index x join SqlBLT.ref_qplan_index i on i.qplan_index_id = x.qplan_index_id
       where  x.qplan_att_id = a.qplan_att_id
       union all
       select 'NoJoinPredicate', null, null, null, null, null, null, null, null, a.no_join_predicates
       where  a.no_join_predicates > 0) w
where  q.last_seen >= case @Grain when 'minute' then @fromMinute when 'hour' then @fromHour else @fromDay end and q.first_seen <= @To
order by q.sqltextid, a.qplan_att_id, w.warning, w.[database], w.[schema], w.[table], w.[column], w.[index], w.convert_issue, w.expression;
end
go
/* SqlBLTPortal.portal_hierarchies
   The Hierarchies report: the top @Top top blockers of the range by their child waits, each with the blocking hierarchies
   beneath it, as lanes over time. The rows come from SqlBLT.session_base (the polls the capture still holds): at each poll in the
   range a top blocker row (T) and the blocked rows (B) that chain up to it through their blocked session ids. A blocked
   row whose blocker was not captured at that poll hangs directly under its top blocker (topblock). The filters (each an id
   list with an exclude flag; an empty list is no filter; @Statements holds sqltextids) apply to the top blocker's last
   T row in the range, and so does @TextFilters, on the text of its statement (as in SqlBLTPortal.portal_report).
   Result set 1, lanes: one row per (top blocker, request): rank of the top blocker, top_request_id, request_id,
   parent_request_id (null for the top blocker; else the request that blocked it at its last blocked poll), depth (0 for
   the top blocker), blt (T or B), the request (session_id, request_start = last_req_start, first_now and last_now =
   the first and last poll the request was seen at, over the whole capture), blocked_from and blocked_to (the first and
   last poll of the range the row was in this hierarchy), polls, wait_ms (the request wait increments at those polls),
   wait_ms_max, child_wait_ms (the increments of the waits beneath it), child_wait_ms_max, descendants (the top blocker's
   distinct blocked requests), segments, the names of its last row (database, application, host, login, wait type,
   resource type, object), database_first (the database at its first poll in the hierarchy) and databases (the distinct
   databases over its polls in it: a request that moves between databases, as a job iterating them does, has more than
   one, and blocks in whichever it is in at the time), and its statement (sqltextid, text_leading).
   Result set 2, segments: the runs of consecutive polls a lane was in the hierarchy (a run breaks where the capture
   polled and the request was not in it): top_request_id, request_id, seg, seg_from, seg_to, seg_end (the next poll after
   seg_to, or seg_to plus the poll interval before it at the end of the capture), polls, wait_ms, child_wait_ms, database
   (at the segment's first poll) and databases (distinct over the segment).
   Result set 3, totals: tops_in_range (the top blockers passing the filters), tops (returned), lanes, segments, polls
   (polls with blocking in the range), from, to.
   Result set 4: the missing index recommendations of SQL Server for the requests of the lanes: per request, statement and
   index recommended for a query (query_hash, query_plan_hash) the request had at a poll of the range in which it was blocked
   or a top blocker, the columns of result set 4 of SqlBLTPortal.portal_report after request_id.
   Result set 5: the attributes of the query plans of the requests of the lanes: per request, statement and combination of
   attributes the request had at a poll of the range in which it was blocked or a top blocker, the columns of result set 5
   of SqlBLTPortal.portal_report after request_id; first_seen and last_seen are the first and the last of those polls. */
create procedure SqlBLTPortal.portal_hierarchies
   @From datetime, @To datetime, @Top int = 10
 , @Statements SqlBLTPortal.portal_ids readonly, @StatementsExclude bit = 0
 , @Databases SqlBLTPortal.portal_ids readonly, @DatabasesExclude bit = 0
 , @Applications SqlBLTPortal.portal_ids readonly, @ApplicationsExclude bit = 0
 , @Hosts SqlBLTPortal.portal_ids readonly, @HostsExclude bit = 0
 , @Logins SqlBLTPortal.portal_ids readonly, @LoginsExclude bit = 0
 , @TextFilters SqlBLTPortal.portal_text_filters readonly
as
begin
set nocount on;
if @From is null or @To is null or @To < @From begin raiserror('SqlBLTPortal.portal_hierarchies: @From and @To are required, @To not before @From', 16, 1); return; end
set @Top = case when isnull(@Top, 10) < 1 then 1 when @Top > 1000 then 1000 else @Top end;
declare @nStmt int = (select count(*) from @Statements), @nDb int = (select count(*) from @Databases), @nApp int = (select count(*) from @Applications), @nHost int = (select count(*) from @Hosts), @nLogin int = (select count(*) from @Logins);
/* the blocked and blocking rows of the polls in the range, with their requests */
select b.[now], b.session_id, b.blocked, b.topblock, b.BLT, b.wait_time_ms, req_wait_ms_inc = isnull(b.req_wait_ms_inc, 0), child_wait_ms = isnull(b.child_wait_ms, 0), child_wait_ms_inc = isnull(b.child_wait_ms_inc, 0)
     , b.sqltextid, b.conn_db_id, b.program_name_id, b.host_name_id, b.login_name_id, b.wait_type_id, b.resource_type_id, b.wait_dbname_id, b.wait_schname_id, b.wait_objname_id, r.request_id
     , b.query_hash, b.query_plan_hash, b.qplan_att_id
into   #p
from   SqlBLT.session_base b
join   SqlBLT.ref_request r on r.session_id = b.session_id and (r.last_req_start = b.last_req_start_time or (r.last_req_start is null and b.last_req_start_time is null))
where  b.[now] >= @From and b.[now] <= @To and b.BLT in ('B', 'T');
create clustered index ix_p on #p ([now], session_id);
/* the chains: from each top blocker row down the blocked rows of the same poll */
with h as (
   select [now], top_request_id = request_id, request_id, parent_request_id = convert(int, null), depth = 0, session_id
   from   #p where BLT = 'T'
   union all
   select c.[now], h.top_request_id, c.request_id, h.request_id, h.depth + 1, c.session_id
   from   h join #p c on c.[now] = h.[now] and c.BLT = 'B' and c.blocked = h.session_id and c.session_id <> h.session_id
   where  h.depth < 64)
select [now], top_request_id, request_id, parent_request_id, depth, session_id into #h from h option (maxrecursion 64);
insert #h ([now], top_request_id, request_id, parent_request_id, depth, session_id)
select p.[now], t.request_id, p.request_id, t.request_id, 1, p.session_id
from   #p p
join   #p t on t.[now] = p.[now] and t.session_id = p.topblock and t.BLT = 'T'
where  p.BLT = 'B' and not exists (select 1 from #h h where h.[now] = p.[now] and h.request_id = p.request_id);
create clustered index ix_h on #h (top_request_id, request_id, [now]);
/* the statements whose text passes @TextFilters: every filter must hold. The whole text is read only where the leading 2,048
   characters may not be all of it */
declare @nText int = (select count(*) from @TextFilters), @nTextKeep int = (select count(*) from @TextFilters where exclude = 0)
      , @textWhole bit = case when exists (select 1 from @TextFilters where op <> 'starts') then 1 else 0 end;
if @nText > 10 or exists (select 1 from @TextFilters where op not in ('starts', 'contains', 'ends') or txt = N'')
begin raiserror('SqlBLTPortal.portal_hierarchies: @TextFilters takes up to ten filters, each with op starts, contains or ends and a text', 16, 1); return; end
create table #sok (sqltextid int not null primary key);
if @nText > 0
   insert #sok (sqltextid)
   select s.sqltextid
   from   SqlBLT.ref_sqltext s
   cross apply (select t = replace(replace(replace(replace(case when @textWhole = 1 and datalength(s.sqltextleading) >= 4096 then convert(nvarchar(max), decompress(isnull(s.sqltext_parsed, s.sqltext_unparsed))) else convert(nvarchar(max), isnull(s.sqltextleading, N'')) end, nchar(13) + nchar(10), N' '), nchar(13), N' '), nchar(10), N' '), nchar(9), N' ') collate Latin1_General_100_CI_AS) x
   where  not exists (select 1 from @TextFilters f
                      cross apply (select p = replace(replace(replace(replace(f.txt, N'\', N'\\'), N'%', N'\%'), N'_', N'\_'), N'[', N'\[') collate Latin1_General_100_CI_AS) e
                      where  f.exclude = case when (f.op = 'starts' and ltrim(x.t) like e.p + N'%' escape N'\') or (f.op = 'contains' and x.t like N'%' + e.p + N'%' escape N'\') or (f.op = 'ends' and rtrim(x.t) like N'%' + e.p escape N'\') then 1 else 0 end)
   option (recompile);
/* the top blockers of the range: ranked by their child waits, filtered on their last T row */
select p.request_id, p.sqltextid, p.conn_db_id, p.program_name_id, p.host_name_id, p.login_name_id
into   #tlast
from   (select request_id, sqltextid, conn_db_id, program_name_id, host_name_id, login_name_id, rn = row_number() over (partition by request_id order by [now] desc) from #p where BLT = 'T') p
where  p.rn = 1;
select p.request_id, p.conn_db_id
into   #tfirst
from   (select request_id, conn_db_id, rn = row_number() over (partition by request_id order by [now]) from #p where BLT = 'T') p
where  p.rn = 1;
select s.request_id, s.polls, s.blocked_from, s.blocked_to, s.wait_ms, s.wait_ms_max, s.child_wait_ms, s.child_wait_ms_max, s.databases, db_first_id = f.conn_db_id
into   #t
from   (select request_id, polls = count(*), blocked_from = min([now]), blocked_to = max([now]), wait_ms = sum(req_wait_ms_inc), wait_ms_max = max(wait_time_ms), child_wait_ms = sum(child_wait_ms_inc), child_wait_ms_max = max(child_wait_ms), databases = count(distinct conn_db_id) from #p where BLT = 'T' group by request_id) s
join   #tlast l on l.request_id = s.request_id
join   #tfirst f on f.request_id = s.request_id
where  (@nStmt = 0 or (@StatementsExclude = 0 and exists (select 1 from @Statements i where i.id = l.sqltextid)) or (@StatementsExclude = 1 and not exists (select 1 from @Statements i where i.id = l.sqltextid)))
  and  (@nText = 0 or exists (select 1 from #sok k where k.sqltextid = l.sqltextid) or (@nTextKeep = 0 and not exists (select 1 from SqlBLT.ref_sqltext s where s.sqltextid = l.sqltextid)))
  and  (@nDb = 0 or (@DatabasesExclude = 0 and exists (select 1 from @Databases i where i.id = l.conn_db_id)) or (@DatabasesExclude = 1 and not exists (select 1 from @Databases i where i.id = l.conn_db_id)))
  and  (@nApp = 0 or (@ApplicationsExclude = 0 and exists (select 1 from @Applications i where i.id = l.program_name_id)) or (@ApplicationsExclude = 1 and not exists (select 1 from @Applications i where i.id = l.program_name_id)))
  and  (@nHost = 0 or (@HostsExclude = 0 and exists (select 1 from @Hosts i where i.id = l.host_name_id)) or (@HostsExclude = 1 and not exists (select 1 from @Hosts i where i.id = l.host_name_id)))
  and  (@nLogin = 0 or (@LoginsExclude = 0 and exists (select 1 from @Logins i where i.id = l.login_name_id)) or (@LoginsExclude = 1 and not exists (select 1 from @Logins i where i.id = l.login_name_id)));
declare @topsInRange int = (select count(*) from #t);
select top (@Top) rank = row_number() over (order by child_wait_ms desc, blocked_from, request_id), * into #tops from #t order by child_wait_ms desc, blocked_from, request_id;
/* the blocked lanes beneath the chosen top blockers: one per (top blocker, request); parent, depth and names from the last blocked poll */
select x.top_request_id, x.request_id, x.parent_request_id, x.depth, x.sqltextid, x.conn_db_id, x.program_name_id, x.host_name_id, x.login_name_id, x.wait_type_id, x.resource_type_id, x.wait_dbname_id, x.wait_schname_id, x.wait_objname_id
     , a.polls, a.blocked_from, a.blocked_to, a.wait_ms, a.wait_ms_max, a.child_wait_ms, a.child_wait_ms_max, a.databases
     , db_first_id = (select top (1) pf.conn_db_id from #h hf join #p pf on pf.[now] = hf.[now] and pf.session_id = hf.session_id where hf.top_request_id = x.top_request_id and hf.request_id = x.request_id and hf.[now] = a.blocked_from)
into   #d
from   (select h.top_request_id, h.request_id, h.parent_request_id, h.depth, p.sqltextid, p.conn_db_id, p.program_name_id, p.host_name_id, p.login_name_id, p.wait_type_id, p.resource_type_id, p.wait_dbname_id, p.wait_schname_id, p.wait_objname_id
             , rn = row_number() over (partition by h.top_request_id, h.request_id order by h.[now] desc, h.depth)
        from   #h h join #p p on p.[now] = h.[now] and p.session_id = h.session_id
        where  h.depth > 0 and h.top_request_id in (select request_id from #tops)) x
join   (select h.top_request_id, h.request_id, polls = count(*), blocked_from = min(h.[now]), blocked_to = max(h.[now]), wait_ms = sum(p.req_wait_ms_inc), wait_ms_max = max(p.wait_time_ms), child_wait_ms = sum(p.child_wait_ms_inc), child_wait_ms_max = max(p.child_wait_ms), databases = count(distinct p.conn_db_id)
        from   #h h join #p p on p.[now] = h.[now] and p.session_id = h.session_id
        where  h.depth > 0 and h.top_request_id in (select request_id from #tops)
        group by h.top_request_id, h.request_id) a on a.top_request_id = x.top_request_id and a.request_id = x.request_id
where  x.rn = 1;
/* the lanes */
select l.top_request_id, l.request_id, l.parent_request_id, l.depth, l.blt, l.polls, l.blocked_from, l.blocked_to, l.wait_ms, l.wait_ms_max, l.child_wait_ms, l.child_wait_ms_max, l.descendants, l.db_first_id, l.databases
     , l.sqltextid, l.conn_db_id, l.program_name_id, l.host_name_id, l.login_name_id, l.wait_type_id, l.resource_type_id, l.wait_dbname_id, l.wait_schname_id, l.wait_objname_id
into   #l
from   (
        select t.top_request_id, t.request_id, parent_request_id = convert(int, null), depth = 0, blt = 'T', t.polls, t.blocked_from, t.blocked_to, t.wait_ms, t.wait_ms_max, t.child_wait_ms, t.child_wait_ms_max
             , descendants = (select count(*) from #d d where d.top_request_id = t.request_id), db_first_id = t.db_first_id, databases = t.databases
             , l.sqltextid, l.conn_db_id, l.program_name_id, l.host_name_id, l.login_name_id, wait_type_id = convert(int, null), resource_type_id = convert(int, null), wait_dbname_id = convert(int, null), wait_schname_id = convert(int, null), wait_objname_id = convert(int, null)
        from   (select top_request_id = request_id, * from #tops) t join #tlast l on l.request_id = t.request_id
        union all
        select d.top_request_id, d.request_id, d.parent_request_id, d.depth, 'B', d.polls, d.blocked_from, d.blocked_to, d.wait_ms, d.wait_ms_max, d.child_wait_ms, d.child_wait_ms_max, null, d.db_first_id, d.databases
             , d.sqltextid, d.conn_db_id, d.program_name_id, d.host_name_id, d.login_name_id, d.wait_type_id, d.resource_type_id, d.wait_dbname_id, d.wait_schname_id, d.wait_objname_id
        from   #d d
       ) l;
/* the segments: the runs of consecutive polls of each lane */
select o.top_request_id, o.request_id, o.[now], brk = case when o.prev_now is null or exists (select 1 from SqlBLT.log_capture g where g.[now] > o.prev_now and g.[now] < o.[now]) then 1 else 0 end
into   #o
from   (select h.top_request_id, h.request_id, h.[now], prev_now = lag(h.[now]) over (partition by h.top_request_id, h.request_id order by h.[now]) from #h h where h.top_request_id in (select request_id from #tops)) o;
select s.top_request_id, s.request_id, s.seg, seg_from = min(s.[now]), seg_to = max(s.[now]), polls = count(*), wait_ms = sum(p.req_wait_ms_inc), child_wait_ms = sum(p.child_wait_ms_inc), databases = count(distinct p.conn_db_id)
into   #s
from   (select top_request_id, request_id, [now], seg = sum(brk) over (partition by top_request_id, request_id order by [now] rows unbounded preceding) from #o) s
join   #h h on h.top_request_id = s.top_request_id and h.request_id = s.request_id and h.[now] = s.[now]
join   #p p on p.[now] = h.[now] and p.session_id = h.session_id
group by s.top_request_id, s.request_id, s.seg;
/* 1 the lanes */
select t.rank, l.top_request_id, l.request_id, l.parent_request_id, l.depth, l.blt, r.session_id, request = convert(nvarchar(10), r.session_id) + N' @ ' + isnull(convert(nvarchar(23), r.last_req_start, 121), N'?')
     , request_start = isnull(r.last_req_start, r.first_now), r.first_now, r.last_now, l.blocked_from, l.blocked_to, l.polls, l.wait_ms, l.wait_ms_max, l.child_wait_ms, l.child_wait_ms_max, l.descendants
     , segments = (select count(*) from #s s where s.top_request_id = l.top_request_id and s.request_id = l.request_id)
     , [database] = d.bpat_value, database_first = df.bpat_value, databases = l.databases, application = p.bpat_value, host = h.bpat_value, login = g.bpat_value, wait_type = w.bpat_value, resource_type = rt.bpat_value
     , [object] = stuff(isnull(N'.' + o7.bpat_value, N'') + isnull(N'.' + o8.bpat_value, N'') + isnull(N'.' + o9.bpat_value, N''), 1, 1, N'')
     , l.sqltextid, text_leading = s.sqltextleading
from   #l l
join   #tops t on t.request_id = l.top_request_id
left join SqlBLT.ref_request r on r.request_id = l.request_id
left join SqlBLT.ref_value d on d.bpat_value_id = l.conn_db_id
left join SqlBLT.ref_value df on df.bpat_value_id = l.db_first_id
left join SqlBLT.ref_value p on p.bpat_value_id = l.program_name_id
left join SqlBLT.ref_value h on h.bpat_value_id = l.host_name_id
left join SqlBLT.ref_value g on g.bpat_value_id = l.login_name_id
left join SqlBLT.ref_value w on w.bpat_value_id = l.wait_type_id
left join SqlBLT.ref_value rt on rt.bpat_value_id = l.resource_type_id
left join SqlBLT.ref_value o7 on o7.bpat_value_id = l.wait_dbname_id
left join SqlBLT.ref_value o8 on o8.bpat_value_id = l.wait_schname_id
left join SqlBLT.ref_value o9 on o9.bpat_value_id = l.wait_objname_id
left join SqlBLT.ref_sqltext s on s.sqltextid = l.sqltextid
order by t.rank, l.depth, l.blocked_from, l.request_id;
/* 2 the segments */
select s.top_request_id, s.request_id, s.seg, s.seg_from, s.seg_to
     , seg_end = isnull((select min(g.[now]) from SqlBLT.log_capture g where g.[now] > s.seg_to), dateadd(ms, isnull(datediff(ms, (select max(g.[now]) from SqlBLT.log_capture g where g.[now] < s.seg_to), s.seg_to), 20000), s.seg_to))
     , s.polls, s.wait_ms, s.child_wait_ms, s.databases
     , [database] = (select top (1) dv.bpat_value from #h hf join #p pf on pf.[now] = hf.[now] and pf.session_id = hf.session_id left join SqlBLT.ref_value dv on dv.bpat_value_id = pf.conn_db_id where hf.top_request_id = s.top_request_id and hf.request_id = s.request_id and hf.[now] = s.seg_from)
from   #s s
order by s.top_request_id, s.request_id, s.seg;
/* 3 the totals */
select tops_in_range = @topsInRange, tops = (select count(*) from #tops), lanes = (select count(*) from #l), segments = (select count(*) from #s), polls = (select count(distinct [now]) from #p), [from] = @From, [to] = @To;
/* 4 the missing index recommendations of the lanes' requests */
select x.request_id, q.sqltextid, m.missing_index_id, [database] = m.dbname, [schema] = m.schname, [table] = m.objname, m.equality_columns, m.inequality_columns, m.included_columns
     , avg_user_impact = max(q.avg_user_impact), user_seeks = sum(q.user_seeks), user_scans = sum(q.user_scans), avg_total_user_cost = max(q.avg_total_user_cost)
     , first_seen = min(q.first_seen), last_seen = max(q.last_seen), queries = count(*)
from   (select distinct p.request_id, p.sqltextid, p.query_hash, p.query_plan_hash from #p p where p.query_hash is not null and p.query_plan_hash is not null and p.request_id in (select l.request_id from #l l)) x
join   SqlBLT.ref_query_missing_index q on q.sqltextid = x.sqltextid and q.query_hash = x.query_hash and q.query_plan_hash = x.query_plan_hash
join   SqlBLT.ref_missing_index m on m.missing_index_id = q.missing_index_id
group by x.request_id, q.sqltextid, m.missing_index_id, m.dbname, m.schname, m.objname, m.equality_columns, m.inequality_columns, m.included_columns
order by x.request_id, q.sqltextid, max(q.avg_user_impact) desc, m.missing_index_id;
/* 5 the attributes of the plans of the lanes' requests */
select x.request_id, x.sqltextid, a.qplanid, a.qplan_att_id, first_seen = x.first_now, last_seen = x.last_now, a.use_plan, plan_guide_db = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.plan_guide_db_id), plan_guide_name = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.plan_guide_name_id)
     , non_parallel_plan_reason = convert(varchar(80), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.non_parallel_plan_reason_id)), a.ce_model_version, optm_early_abort_reason = convert(varchar(30), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = a.optm_early_abort_reason_id))
     , w.warning, w.convert_issue, w.to_type, w.[database], w.[schema], w.[table], w.[column], w.[index], w.expression, w.joins
from   (select p.request_id, p.sqltextid, p.qplan_att_id, first_now = min(p.[now]), last_now = max(p.[now]) from #p p
        where p.qplan_att_id is not null and p.request_id in (select l.request_id from #l l) group by p.request_id, p.sqltextid, p.qplan_att_id) x
join   SqlBLT.ref_qplan_attribute a on a.qplan_att_id = x.qplan_att_id
outer apply (
       select warning = convert(varchar(30), 'PlanAffectingConvert'), convert_issue = convert(varchar(20), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = v.convert_issue_id)), to_type = convert(nvarchar(60), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = v.to_type_id))
            , [database] = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.dbname_id), [schema] = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.schname_id), [table] = (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.objname_id), [column] = c.colname
            , [index] = convert(nvarchar(128), null), v.expression, joins = convert(smallint, null)
       from   SqlBLT.ref_qplan_att_convert x
       join   SqlBLT.ref_qplan_convert v on v.qplan_convert_id = x.qplan_convert_id
       left join SqlBLT.ref_qplan_column c on c.qplan_column_id = v.qplan_column_id
       where  x.qplan_att_id = a.qplan_att_id
       union all
       select 'ColumnsWithNoStatistics', null, null, (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.dbname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.schname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = c.objname_id), c.colname, null, null, null
       from   SqlBLT.ref_qplan_att_no_statistics x join SqlBLT.ref_qplan_column c on c.qplan_column_id = x.qplan_column_id
       where  x.qplan_att_id = a.qplan_att_id
       union all
       select 'UnmatchedIndexes', null, null, (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = i.dbname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = i.schname_id), (select r.qplan_value from SqlBLT.ref_qplan_value r where r.qplan_value_id = i.objname_id), null, i.indexname, null, null
       from   SqlBLT.ref_qplan_att_unmatched_index x join SqlBLT.ref_qplan_index i on i.qplan_index_id = x.qplan_index_id
       where  x.qplan_att_id = a.qplan_att_id
       union all
       select 'NoJoinPredicate', null, null, null, null, null, null, null, null, a.no_join_predicates
       where  a.no_join_predicates > 0) w
order by x.request_id, x.sqltextid, a.qplan_att_id, w.warning, w.[database], w.[schema], w.[table], w.[column], w.[index], w.convert_issue, w.expression;
end
go
/* SqlBLTPortal.portal_qplan_warnings
   The warnings of the query optimizer in the plans of the requests captured, found within @From..@To: which columns have no
   statistics, which conversions affect a plan, which filtered indexes a parameterised statement cannot use, and which
   statements join without a join predicate.
   Result set 1: one row per warning and object: warning (PlanAffectingConvert, ColumnsWithNoStatistics, UnmatchedIndexes or
   NoJoinPredicate), id (the object's row: qplan_convert_id, qplan_column_id or qplan_index_id; 0 for NoJoinPredicate),
   convert_issue, to_type, database, schema, table, column, index, expression, the number of statement texts and of plans it
   was found with (statements, qplans), first_seen and last_seen.
   Result set 2: the statements of each warning, the latest seen first, @Top rows at most: warning, id, sqltextid,
   text_leading, qplans, first_seen, last_seen. */
create procedure SqlBLTPortal.portal_qplan_warnings @From datetime, @To datetime, @Top int = 1000
as
begin
set nocount on;
if @From is null or @To is null or @To < @From begin raiserror('SqlBLTPortal.portal_qplan_warnings: @From and @To are required, @To not before @From', 16, 1); return; end
set @Top = case when isnull(@Top, 1000) < 1 then 1 when @Top > 10000 then 10000 else @Top end;
/* the combinations a statement text had within the range, then one row per statement, plan, warning and object */
select q.sqltextid, q.qplan_att_id, a.qplanid, q.first_seen, q.last_seen, a.no_join_predicates
into   #q
from   SqlBLT.ref_query_qplan_attribute q
join   SqlBLT.ref_qplan_attribute a on a.qplan_att_id = q.qplan_att_id
where  q.last_seen >= @From and q.first_seen <= @To;
select x.sqltextid, x.qplanid, x.first_seen, x.last_seen, x.warning, x.id
into   #w
from  (select q.sqltextid, q.qplanid, q.first_seen, q.last_seen, warning = convert(varchar(30), 'PlanAffectingConvert'), id = x.qplan_convert_id from #q q join SqlBLT.ref_qplan_att_convert x on x.qplan_att_id = q.qplan_att_id
       union all
       select q.sqltextid, q.qplanid, q.first_seen, q.last_seen, 'ColumnsWithNoStatistics', x.qplan_column_id from #q q join SqlBLT.ref_qplan_att_no_statistics x on x.qplan_att_id = q.qplan_att_id
       union all
       select q.sqltextid, q.qplanid, q.first_seen, q.last_seen, 'UnmatchedIndexes', x.qplan_index_id from #q q join SqlBLT.ref_qplan_att_unmatched_index x on x.qplan_att_id = q.qplan_att_id
       union all
       select q.sqltextid, q.qplanid, q.first_seen, q.last_seen, 'NoJoinPredicate', 0 from #q q where q.no_join_predicates > 0) x;
/* 1 the warnings */
select w.warning, w.id, convert_issue = convert(varchar(20), vi.qplan_value), to_type = convert(nvarchar(60), vt.qplan_value)
     , [database] = vd.qplan_value, [schema] = vs.qplan_value, [table] = vo.qplan_value
     , [column] = coalesce(c.colname, n.colname), [index] = i.indexname, v.expression
     , statements = count(distinct w.sqltextid), qplans = count(distinct w.qplanid), first_seen = min(w.first_seen), last_seen = max(w.last_seen)
from   #w w
left join SqlBLT.ref_qplan_convert v on w.warning = 'PlanAffectingConvert' and v.qplan_convert_id = w.id
left join SqlBLT.ref_qplan_column c on c.qplan_column_id = v.qplan_column_id
left join SqlBLT.ref_qplan_column n on w.warning = 'ColumnsWithNoStatistics' and n.qplan_column_id = w.id
left join SqlBLT.ref_qplan_index i on w.warning = 'UnmatchedIndexes' and i.qplan_index_id = w.id
left join SqlBLT.ref_qplan_value vi on vi.qplan_value_id = v.convert_issue_id
left join SqlBLT.ref_qplan_value vt on vt.qplan_value_id = v.to_type_id
left join SqlBLT.ref_qplan_value vd on vd.qplan_value_id = coalesce(c.dbname_id, n.dbname_id, i.dbname_id)
left join SqlBLT.ref_qplan_value vs on vs.qplan_value_id = coalesce(c.schname_id, n.schname_id, i.schname_id)
left join SqlBLT.ref_qplan_value vo on vo.qplan_value_id = coalesce(c.objname_id, n.objname_id, i.objname_id)
group by w.warning, w.id, vi.qplan_value, vt.qplan_value, vd.qplan_value, vs.qplan_value, vo.qplan_value, coalesce(c.colname, n.colname), i.indexname, v.expression
order by w.warning, count(distinct w.sqltextid) desc, max(w.last_seen) desc, w.id;
/* 2 the statements of each warning */
select top (@Top) w.warning, w.id, w.sqltextid, text_leading = s.sqltextleading, qplans = count(distinct w.qplanid), first_seen = min(w.first_seen), last_seen = max(w.last_seen)
from   #w w
left join SqlBLT.ref_sqltext s on s.sqltextid = w.sqltextid
group by w.warning, w.id, w.sqltextid, s.sqltextleading
order by max(w.last_seen) desc, w.warning, w.id, w.sqltextid;
end
go

/* The database role of the report application's users: EXECUTE on the schema covers the report procedures and their table types, and
   the procedures read the SqlBLT tables by ownership chaining; a member can neither read the tables directly nor run the collector,
   the aggregation or the partition maintenance. A DBA adds the members (the guide, section 5.2); nothing else is granted. */
if database_principal_id('SqlBLT_Reader') is null create role SqlBLT_Reader;
grant execute on schema::SqlBLTPortal to SqlBLT_Reader;
go

/* ===== SECTION 10: RESULT ===== */
set noexec off;
go
begin
declare @job nvarchar(60) = N'not created: Azure SQL Database has no SQL Server Agent', @job2 nvarchar(60) = N'not created: Azure SQL Database has no SQL Server Agent', @job3 nvarchar(60) = N'not created: Azure SQL Database has no SQL Server Agent', @owner sysname = N'';
if convert(int, serverproperty('EngineEdition')) <> 5
   exec sp_executesql N'select @s = case when exists (select 1 from msdb.dbo.sysjobs where name = N''SqlBLT_Collector'') then N''created'' else N''not created'' end
                            , @s2 = case when exists (select 1 from msdb.dbo.sysjobs where name = N''SqlBLT_Aggregate'') then N''created'' else N''not created'' end
                            , @s3 = case when exists (select 1 from msdb.dbo.sysjobs where name = N''SqlBLT_Metrics'') then N''created'' else N''not created'' end
                            , @o = isnull((select l.name from msdb.dbo.sysjobs j join sys.server_principals l on l.sid = j.owner_sid where j.name = N''SqlBLT_Collector''), N'''');'
                     , N'@s nvarchar(60) output, @s2 nvarchar(60) output, @s3 nvarchar(60) output, @o sysname output', @s = @job output, @s2 = @job2 output, @s3 = @job3 output, @o = @owner output;
declare @objects int, @parsers int, @functions int, @report int, @outcome varchar(60), @json int, @interp int, @inmem int;
select @objects = count(*) from sys.objects where schema_id = schema_id('SqlBLT') and type in ('U', 'V', 'TR', 'FN', 'TF', 'P');
select @parsers = count(*) from sys.objects where schema_id = schema_id('SqlBLT') and type in ('FN', 'TF') and name like N'fnParse%';
/* the parsers: the interpreted ones always, the natively compiled ones both or neither; the rowset function where the database
   reads JSON (compatibility level 130 or higher) */
select @json = case when compatibility_level >= 130 then 1 else 0 end from sys.databases where database_id = db_id();
set @interp = case when object_id('SqlBLT.fnParseSQLJson_Interp', 'FN') is not null and object_id('SqlBLT.fnParseQPlan_Interp', 'FN') is not null and (@json = 0 or object_id('SqlBLT.fnParseSQL', 'TF') is not null) then 1 else 0 end;
set @inmem = case when object_id('SqlBLT.fnParseSQLJson_InMem', 'FN') is not null and object_id('SqlBLT.fnParseQPlan_InMem', 'FN') is not null then 1 else 0 end;
select @report = count(*) from sys.objects where schema_id = schema_id('SqlBLTPortal') and type = 'P';
select @functions = count(*) from sys.partition_functions where name in (N'pfSqlBLT', N'pfSqlBLTSecond', N'pfSqlBLTMinute', N'pfSqlBLTHour', N'pfSqlBLTDay', N'pfSqlBLTMetric', N'pfSqlBLTMetricMinute', N'pfSqlBLTMetricHour', N'pfSqlBLTMetricDay');
select @outcome = outcome from #sqlblt_install;
select result = case when @outcome <> 'created' then @outcome when @objects - @parsers = 65 and @interp = 1 and @parsers = 2 + @json + 2 * @inmem and @functions = 9 and type_id('SqlBLT.sessions_rows') is not null and @report = 11 and type_id('SqlBLTPortal.portal_ids') is not null and type_id('SqlBLTPortal.portal_text_filters') is not null and database_principal_id('SqlBLT_Reader') is not null then 'created' else 'incomplete: see the messages' end
     , objects = @objects
     , report_procedures = @report
     , reader_role = case when database_principal_id('SqlBLT_Reader') is null then 'missing' else 'created' end
     , partition_functions = @functions
     , session_base_partitions = (select fanout from sys.partition_functions where name = N'pfSqlBLT')
     , parsers = case when @inmem = 1 then 'in-memory' when @interp = 1 then 'interpreted' else 'missing' end
     , collector_job = @job
     , aggregate_job = @job2
     , metrics_job = @job3
     , job_owner = @owner
     , version = (select top (1) version from SqlBLT.config_version order by installed desc, version desc);
drop table #sqlblt_install;
if object_id('tempdb..#sqlblt_run') is not null drop procedure #sqlblt_run;
end
go
