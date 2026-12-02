/* SqlBLT 20261130.1.2 uninstall: run in the database that holds the SqlBLT schema. Drops the jobs SqlBLT_Collector, SqlBLT_Metrics and
   SqlBLT_Aggregate, the database role SqlBLT_Reader with its members, every object of the schemas SqlBLTPortal and SqlBLT (with ALL
   captured data), both schemas, and the partition schemes and functions of SqlBLT (every scheme whose name starts with psSqlBLT and
   every function whose name starts with pfSqlBLT). A memory-optimized filegroup stays: before SQL Server 2025 it cannot be removed
   from a database. */
set nocount on;
set xact_abort on;
declare @sql nvarchar(max), @n int = 0, @pass int = 0, @left int;
/* 1 the jobs */
if convert(int, serverproperty('EngineEdition')) <> 5
begin
   if exists (select 1 from msdb.dbo.sysjobs where name = N'SqlBLT_Collector') begin exec msdb.dbo.sp_delete_job @job_name = N'SqlBLT_Collector'; set @n += 1; end
   if exists (select 1 from msdb.dbo.sysjobs where name = N'SqlBLT_Metrics') begin exec msdb.dbo.sp_delete_job @job_name = N'SqlBLT_Metrics'; set @n += 1; end
   if exists (select 1 from msdb.dbo.sysjobs where name = N'SqlBLT_Aggregate') begin exec msdb.dbo.sp_delete_job @job_name = N'SqlBLT_Aggregate'; set @n += 1; end
end
/* 2 the role: its members first, then the role */
if database_principal_id('SqlBLT_Reader') is not null
begin
   declare m cursor local fast_forward for
      select m.name from sys.database_role_members rm join sys.database_principals m on m.principal_id = rm.member_principal_id
      where rm.role_principal_id = database_principal_id('SqlBLT_Reader');
   open m; fetch next from m into @sql;
   while @@fetch_status = 0 begin set @sql = N'alter role SqlBLT_Reader drop member ' + quotename(@sql); exec (@sql); fetch next from m into @sql; end
   close m; deallocate m;
   drop role SqlBLT_Reader; set @n += 1;
end
/* the foreign keys of the SqlBLT tables, so that the tables drop in any order */
declare f cursor local fast_forward for
   select N'alter table ' + quotename(schema_name(schema_id)) + N'.' + quotename(object_name(parent_object_id)) + N' drop constraint ' + quotename(name)
   from sys.foreign_keys where schema_id in (schema_id('SqlBLT'), schema_id('SqlBLTPortal'));
open f; fetch next from f into @sql;
while @@fetch_status = 0 begin exec (@sql); fetch next from f into @sql; end
close f; deallocate f;
/* 3 the objects of both schemas: views (their triggers go with them), procedures, functions, tables, then table types; a drop that fails
   on a dependency (the schema-bound parsing functions) is retried in the next pass */
while @pass < 10 and (exists (select 1 from sys.objects where schema_id in (schema_id('SqlBLT'), schema_id('SqlBLTPortal')) and parent_object_id = 0 and type in ('V', 'P', 'FN', 'IF', 'TF', 'U', 'SO'))
                      or exists (select 1 from sys.table_types where schema_id in (schema_id('SqlBLT'), schema_id('SqlBLTPortal'))))
begin
   set @pass += 1;
   declare c cursor local fast_forward for
      select x.stmt from (
         select stmt = N'drop ' + case type when 'V' then N'view' when 'P' then N'procedure' when 'U' then N'table' when 'SO' then N'sequence' else N'function' end + N' ' + quotename(schema_name(schema_id)) + N'.' + quotename(name)
              , ord = case type when 'V' then 1 when 'P' then 2 when 'FN' then 3 when 'IF' then 3 when 'TF' then 3 when 'U' then 4 else 5 end, name
         from sys.objects where schema_id in (schema_id('SqlBLT'), schema_id('SqlBLTPortal')) and parent_object_id = 0 and type in ('V', 'P', 'FN', 'IF', 'TF', 'U', 'SO')
         union all select N'drop type ' + quotename(schema_name(schema_id)) + N'.' + quotename(name), 6, name from sys.table_types where schema_id in (schema_id('SqlBLT'), schema_id('SqlBLTPortal'))) x
      order by x.ord, x.name;
   open c; fetch next from c into @sql;
   while @@fetch_status = 0
   begin
      begin try exec (@sql); set @n += 1; end try begin catch end catch   -- retried next pass
      fetch next from c into @sql;
   end
   close c; deallocate c;
end
select @left = count(*) from sys.objects where schema_id in (schema_id('SqlBLT'), schema_id('SqlBLTPortal')) and parent_object_id = 0;
if @left > 0 or exists (select 1 from sys.table_types where schema_id in (schema_id('SqlBLT'), schema_id('SqlBLTPortal')))
   raiserror('SqlBLT uninstall: objects remain in the schemas after %d passes; drop them by hand, then run this script again', 16, 1, @pass);
else
begin
   if schema_id('SqlBLTPortal') is not null begin drop schema SqlBLTPortal; set @n += 1; end
   if schema_id('SqlBLT') is not null begin drop schema SqlBLT; set @n += 1; end
   /* 4 the partition schemes, then their functions */
   declare p cursor local fast_forward for
      select x.stmt from (
         select stmt = N'drop partition scheme ' + quotename(name), ord = 1 from sys.partition_schemes where name like N'psSqlBLT%'
         union all select N'drop partition function ' + quotename(name), 2 from sys.partition_functions where name like N'pfSqlBLT%') x
      order by x.ord;
   open p; fetch next from p into @sql;
   while @@fetch_status = 0 begin exec (@sql); set @n += 1; fetch next from p into @sql; end
   close p; deallocate p;
   print N'SqlBLT uninstall: ' + convert(nvarchar(10), @n) + N' objects dropped (jobs, role, schema objects, schemas, partition schemes and functions).';
end
go
