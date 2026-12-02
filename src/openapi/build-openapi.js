// SqlBLT API: writes the description of the API, ..\SqlBLTPortal\openapi.json (OpenAPI 3.1), which the executable embeds
// and serves at api/v1/openapi.json. The description is kept here as tables: one line per column of every result set, with its
// type and its meaning, so that a change of a report procedure is made in one place.
//   node build-openapi.js
// test\Test-Api.ps1 compares the columns that every operation returns with this description.
// Column types: i integer, n number, s string, b boolean, t time (the clock of the instance, yyyy-MM-ddTHH:mm:ss.fff, no time zone);
// a ? after the type: the value may be null.
'use strict';
const fs = require('fs'), path = require('path');

const TIME = 'A time of the clock of the SQL Server instance, as yyyy-MM-ddTHH:mm:ss.fff, without a time zone.';
function col([name, type, description]) {
  const nullable = type.endsWith('?'), k = type[0];
  const base = k === 'i' ? 'integer' : k === 'n' ? 'number' : k === 'b' ? 'boolean' : 'string';
  const o = { title: name, type: nullable ? [base, 'null'] : base, description };
  if (k === 't') o.pattern = '^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}\\.\\d{3}$';
  return o;
}
// a result set of a report procedure: {"cols": [...], "rows": [[...], ...]}
function resultSet(description, cols) {
  return {
    type: 'object', description, required: ['cols', 'rows'],
    properties: {
      cols: { type: 'array', description: 'The names of the columns, in the order of the values of a row.', const: cols.map(c => c[0]) },
      rows: { type: 'array', description: 'One array per row: the values in the order of cols.', items: { type: 'array', prefixItems: cols.map(col), minItems: cols.length, maxItems: cols.length } }
    }
  };
}

// ---- the measures that several result sets share
const M = {
  samples: ['samples', 'i', 'The samples: the rows SqlBLT logged for the requests at its polls.'],
  observed_s: ['observed_s', 'i', 'The time the requests were observed: the sum of the gaps between the polls of their samples, in seconds.'],
  wait_ms: ['wait_ms', 'i', 'The wait of the requests within the poll windows, in milliseconds.'],
  wait_ms_max: ['wait_ms_max', 'i', 'The largest wait time of a request that was sampled, in milliseconds.'],
  elapsed_ms_max: ['elapsed_ms_max', 'i', 'The largest elapsed time of a request that was sampled, in milliseconds.'],
  child_wait_ms: ['child_wait_ms', 'i', 'The child wait: the wait, within the poll windows, of the requests blocked under these requests, directly or through other blocked requests, in milliseconds.'],
  child_wait_ms_max: ['child_wait_ms_max', 'i', 'The largest child wait sampled at one poll, in milliseconds.'],
  cpu_ms: ['cpu_ms', 'i', 'The CPU time the requests used within the poll windows, in milliseconds.'],
  logical_reads: ['logical_reads', 'i', 'The logical reads of the requests within the poll windows.']
};
const MI_LIMITS = 'Absent where the SqlBLT of the database does not store them; SqlBLT stores them only with the setting CaptureMissingIndexes of SqlBLT.Collect at 1. On SQL Server 2019 and later SqlBLT reads them from the missing index views at every poll. On SQL Server 2016 and 2017 it reads them from the query plans it fetches. With the setting QPlanLogAttributes of SqlBLT.Collect at 1 (installed by default, 1, but configurable by changing its row of SqlBLT.config_setting) it fetches the plan of every request at every poll. With QPlanLogAttributes at 0 and QPlanSkipStorageOfKnownHashes at 1 it does not fetch again a plan whose query_plan_hash it already holds: a statement may then lack a recommendation that SQL Server holds.';
const QA_LIMITS = 'Absent where the SqlBLT of the database does not store them; SqlBLT stores them only with the setting QPlanLogAttributes of SqlBLT.Collect at 1 (installed by default, 1, but configurable by changing its row of SqlBLT.config_setting). SqlBLT reads them at every poll from the compiled plan of each request: a warning that SQL Server raises only while a statement executes (a spill to tempdb, a memory grant warning) is not in a compiled plan and is not stored.';
const qplanAttribute = [
  ['sqltextid', 'i', 'The statement whose request had the plan.'],
  ['qplanid', 'i', 'The query plan, for plan.'],
  ['qplan_att_id', 'i', 'The combination of attributes: one plan may have several over time. Every row of a combination repeats the columns up to optm_early_abort_reason.'],
  ['first_seen', 't', 'The first poll at which a request captured had the statement with this combination.'],
  ['last_seen', 't', 'The last poll at which one had.'],
  ['use_plan', 'b?', 'true: the plan is forced (a USE PLAN hint, a plan guide or Query Store). null: the plan does not say.'],
  ['plan_guide_db', 's?', 'The database of the plan guide applied.'],
  ['plan_guide_name', 's?', 'The plan guide applied.'],
  ['non_parallel_plan_reason', 's?', 'Why the plan is serial, as SQL Server states it (for example MaxDOPSetToOne); null where SQL Server gives no reason.'],
  ['ce_model_version', 'i?', 'The cardinality estimation model the plan was compiled with (70 is the legacy estimator).'],
  ['optm_early_abort_reason', 's?', 'Why the optimization ended early: TimeOut or MemoryLimitExceeded (the plan may be poor for it), or GoodEnoughPlanFound.'],
  ['warning', 's?', 'The warning of the query optimizer this row holds: PlanAffectingConvert, ColumnsWithNoStatistics, UnmatchedIndexes or NoJoinPredicate. null: the combination has no warning, and this is its only row.'],
  ['convert_issue', 's?', 'PlanAffectingConvert: Seek Plan (the conversion kept SQL Server from an index seek) or Cardinality Estimate (it may have affected the row estimate; SQL Server raises this one also for conversions that cannot change the plan, so alone it is weak evidence).'],
  ['to_type', 's?', 'PlanAffectingConvert: the data type converted to.'],
  ['database', 's?', 'The database of the column or index the warning names.'],
  ['schema', 's?', 'Its schema.'],
  ['table', 's?', 'Its table or view.'],
  ['column', 's?', 'PlanAffectingConvert: the column converted, where the expression converts one. ColumnsWithNoStatistics: the column the optimizer had no statistics for.'],
  ['index', 's?', 'UnmatchedIndexes: the filtered index that the statement, being parameterised, cannot use.'],
  ['expression', 's?', 'PlanAffectingConvert: the conversion as SQL Server states it, its literals replaced; the first 400 characters.'],
  ['joins', 'i?', 'NoJoinPredicate: the number of joins of the plan without a join predicate.']
];
const warningCols = [
  ['warning', 's', 'The warning of the query optimizer: PlanAffectingConvert, ColumnsWithNoStatistics, UnmatchedIndexes or NoJoinPredicate.'],
  ['id', 'i', 'The object the warning names, as SqlBLT numbers it within the warning; 0 for NoJoinPredicate. With warning it joins the two result sets.']
];
const missingIndex = [
  ['sqltextid', 'i', 'The statement the recommendation belongs to.'],
  ['missing_index_id', 'i', 'The id of the recommended index in SqlBLT.'],
  ['database', 's?', 'The database of the table.'],
  ['schema', 's?', 'The schema of the table.'],
  ['table', 's?', 'The table.'],
  ['equality_columns', 's?', 'The columns for equality predicates, as SQL Server lists them.'],
  ['inequality_columns', 's?', 'The columns for inequality predicates, as SQL Server lists them.'],
  ['included_columns', 's?', 'The columns to include, as SQL Server lists them.'],
  ['avg_user_impact', 'n?', 'SQL Server\'s estimate of the percentage by which the index would lower the cost of the queries: the largest over the queries.'],
  ['user_seeks', 'i?', 'The seeks the index would have served, summed over the queries.'],
  ['user_scans', 'i?', 'The scans the index would have served, summed over the queries.'],
  ['avg_total_user_cost', 'n?', 'SQL Server\'s average cost of the queries the index would lower: the largest over the queries.'],
  ['first_seen', 't?', 'When SqlBLT first stored the recommendation.'],
  ['last_seen', 't?', 'When SqlBLT last stored the recommendation.'],
  ['queries', 'i', 'The number of queries of the statement for which SQL Server recommended the index.']
];

// ---- the result sets
const RS = {
  names: resultSet('The values of the filter dimensions seen in the range, with the requests and samples of each.', [
    ['kind', 's', 'The dimension: blt, database, application, host, login, wait_type or resource_type.'],
    ['id', 'i', 'The id of the value: what a filter of report or hierarchies takes. For blt: 1 Blocked, 2 Top Blockers, 3 Long Running (the parameter blt of report takes the letters B, T and L instead).'],
    ['name', 's', 'The value: a database, an application, a host, a login, a wait type or a resource type; (none) for an unknown value.'],
    ['requests', 'i', 'The distinct requests with that value in the range.'],
    M.samples
  ]),
  rows: resultSet('The TopX report: the top rows, ordered by the aggregate chosen.', [
    ['rank', 'i', 'The rank of the row: 1 is the first.'],
    ['sqltextid', 'i', 'The statement of the row, for text and statement; -1 when the report is not split by statement, or when the statement of the requests is not known.'],
    ['text_leading', 's?', 'The leading text of the statement.'],
    ['blt', 's', 'The role: B blocked, T top blocker (the head of a blocking chain), L long running; - when the report is not split by role.'],
    ['blt_name', 's?', 'Blocked, Top Blockers or Long Running.'],
    ['database_id', 'i', 'The id of the database; -1 when the report is not split by database, or when the value is not known.'],
    ['database', 's?', 'The database of the requests.'],
    ['application_id', 'i', 'The id of the application; -1 when the report is not split by application, or when the value is not known.'],
    ['application', 's?', 'The application (program name) of the sessions.'],
    ['host_id', 'i', 'The id of the host; -1 when the report is not split by host, or when the value is not known.'],
    ['host', 's?', 'The host of the sessions.'],
    ['login_id', 'i', 'The id of the login; -1 when the report is not split by login, or when the value is not known.'],
    ['login', 's?', 'The login of the sessions.'],
    ['wait_type_id', 'i', 'The id of the wait type; -1 when the report is not split by wait type, or when the value is not known.'],
    ['wait_type', 's?', 'The wait type.'],
    ['resource_type_id', 'i', 'The id of the resource type; -1 when the report is not split by resource type, or when the value is not known.'],
    ['resource_type', 's?', 'The type of the resource waited for.'],
    ['requests', 'i', 'The requests of the row. A request that ran several statements of the row counts once for each of them.'],
    ['statements', 'i', 'The distinct statements of the row.'],
    ['buckets', 'i', 'The time buckets of the grain in which the row has samples.'],
    M.samples, M.observed_s,
    ['total', 'n', 'The measure chosen, summed over the requests of the row, in milliseconds.'],
    ['avg', 'n', 'The average of the measure per request of the row, in milliseconds.'],
    ['min', 'n', 'The least total of the measure of one request of the row, in milliseconds.'],
    ['max', 'n', 'The greatest total of the measure of one request of the row, in milliseconds.'],
    M.wait_ms, M.wait_ms_max, M.elapsed_ms_max, M.child_wait_ms, M.child_wait_ms_max, M.cpu_ms, M.logical_reads
  ]),
  series: resultSet('The measure of each top row per time bucket: the series of the chart.', [
    ['rank', 'i', 'The rank of the row in rows.'],
    ['agg_time', 't', 'The start of the time bucket.'],
    ['value', 'n', 'The measure chosen in that bucket, in milliseconds.'],
    M.samples
  ]),
  reportTotals: resultSet('One row: the totals of every row that passed the filters, not only of the top rows.', [
    ['requests', 'i', 'The distinct requests.'],
    ['statements', 'i', 'The distinct statements.'],
    ['samples', 'i?', 'The samples.'],
    ['buckets', 'i', 'The time buckets with samples.'],
    ['total', 'n?', 'The measure chosen, summed, in milliseconds.'],
    ['observed_s', 'i?', 'The time observed, in seconds.'],
    ['wait_ms', 'i?', 'The wait within the poll windows, in milliseconds.'],
    ['child_wait_ms', 'i?', 'The child wait within the poll windows, in milliseconds.'],
    ['first_bucket', 't?', 'The first time bucket with samples.'],
    ['last_bucket', 't?', 'The last time bucket with samples.'],
    ['rows_', 'i', 'The number of rows the report holds before the top is taken.'],
    ['grain', 's', 'The grain of the report: minute, hour or day.'],
    ['measure', 's', 'The measure of the report: wait, elapsed or child.']
  ]),
  reportMissing: resultSet('The missing index recommendations of SQL Server for the statements of the top rows, whatever the roles of the report: those whose time from first_seen to last_seen overlaps the range. Ordered by statement, then by avg_user_impact, the greatest first. Empty unless the report is split by statement (split.statement true). For the long running statements (role L) this is the only source of the recommendations: hierarchies holds blocked requests and top blockers only. ' + MI_LIMITS, missingIndex),
  lanes: resultSet('The Timeline report: one row per top blocker and per request blocked under it. A top blocker and its blocked requests form a blocking hierarchy.', [
    ['rank', 'i', 'The rank of the top blocker by its child wait: 1 is the first.'],
    ['top_request_id', 'i', 'The request that is the top blocker of the hierarchy.'],
    ['request_id', 'i', 'The request of this lane, for request.'],
    ['parent_request_id', 'i?', 'The request that blocked this one at its last blocked poll; null for the top blocker.'],
    ['depth', 'i', '0 for the top blocker; else the number of requests between this one and the top blocker, plus 1.'],
    ['blt', 's', 'T for the top blocker, B for a blocked request.'],
    ['session_id', 'i?', 'The session of the request.'],
    ['request', 's?', 'The request as shown: the session id, @, and the start of the request as yyyy-MM-dd HH:mm:ss.fff (? when the start is not known).'],
    ['request_start', 't?', 'The start of the request.'],
    ['first_now', 't?', 'The first poll at which the request was seen, over the whole capture.'],
    ['last_now', 't?', 'The last poll at which the request was seen, over the whole capture.'],
    ['blocked_from', 't', 'The first poll of the range at which the request was in this hierarchy.'],
    ['blocked_to', 't', 'The last poll of the range at which the request was in this hierarchy.'],
    ['polls', 'i', 'The polls of the range at which the request was in this hierarchy.'],
    ['wait_ms', 'i?', 'The wait of the request within those poll windows, in milliseconds.'],
    ['wait_ms_max', 'i?', 'The largest wait time of the request sampled at those polls, in milliseconds.'],
    ['child_wait_ms', 'i?', 'The wait, within those poll windows, of the requests blocked under this one, in milliseconds.'],
    ['child_wait_ms_max', 'i?', 'The largest child wait sampled at one of those polls, in milliseconds.'],
    ['descendants', 'i?', 'For the top blocker: the distinct requests blocked under it. Null for a blocked request.'],
    ['segments', 'i', 'The segments of this lane in segments.'],
    ['database', 's?', 'The database of the request at its last poll in the hierarchy.'],
    ['database_first', 's?', 'The database of the request at its first poll in the hierarchy.'],
    ['databases', 'i', 'The distinct databases of the request over its polls in the hierarchy.'],
    ['application', 's?', 'The application (program name) of the session.'],
    ['host', 's?', 'The host of the session.'],
    ['login', 's?', 'The login of the session.'],
    ['wait_type', 's?', 'The wait type of a blocked request at its last blocked poll; null for the top blocker.'],
    ['resource_type', 's?', 'The type of the resource a blocked request waited for; null for the top blocker.'],
    ['object', 's?', 'The object a blocked request waited for, as database.schema.object; for a lock on a database, the database alone; for a latch on a page that belongs to no object, the database and the kind of page (for example msdb.boot page); null for the top blocker.'],
    ['sqltextid', 'i?', 'The statement of the request at its last poll in the hierarchy, for text and statement.'],
    ['text_leading', 's?', 'The leading text of that statement.']
  ]),
  segments: resultSet('The runs of consecutive polls at which a lane was in its hierarchy: the bars of the Timeline.', [
    ['top_request_id', 'i', 'The top blocker of the hierarchy.'],
    ['request_id', 'i', 'The request of the lane.'],
    ['seg', 'i', 'The number of the segment within the lane.'],
    ['seg_from', 't', 'The first poll of the segment.'],
    ['seg_to', 't', 'The last poll of the segment.'],
    ['seg_end', 't?', 'The end of the segment: the next poll after seg_to.'],
    ['polls', 'i', 'The polls of the segment.'],
    ['wait_ms', 'i?', 'The wait of the request within the poll windows of the segment, in milliseconds.'],
    ['child_wait_ms', 'i?', 'The child wait within the poll windows of the segment, in milliseconds.'],
    ['databases', 'i', 'The distinct databases of the request over the segment.'],
    ['database', 's?', 'The database of the request at the first poll of the segment.']
  ]),
  hierTotals: resultSet('One row: the totals of the Timeline report.', [
    ['tops_in_range', 'i', 'The top blockers of the range that passed the filters.'],
    ['tops', 'i', 'The top blockers returned.'],
    ['lanes', 'i', 'The lanes returned.'],
    ['segments', 'i', 'The segments returned.'],
    ['polls', 'i', 'The polls of the range at which blocking was captured.'],
    ['from', 't', 'The start of the range.'],
    ['to', 't', 'The end of the range.']
  ]),
  reportAttributes: resultSet('The attributes of the query plans of the statements of the top rows, found within the range: the warnings of the query optimizer (which column has no statistics, which conversion affects a plan, which filtered index a parameterised statement cannot use, how many joins have no join predicate) and what else SqlBLT logs of a plan besides its shape. One row per statement, combination of attributes and warning; a combination without a warning is one row with warning null. Ordered by statement, combination and warning. Empty unless the report is split by statement (split.statement true). ' + QA_LIMITS, qplanAttribute),
  hierAttributes: resultSet('The attributes of the query plans of the requests of the lanes: for a plan the request had at a poll of the range at which it was blocked or a top blocker. One row per request, statement, combination of attributes and warning; a combination without a warning is one row with warning null. ' + QA_LIMITS, [['request_id', 'i', 'The request of a lane.'], ['sqltextid', 'i?', 'The statement the request ran with the plan.'], ...qplanAttribute.slice(1, 3), ['first_seen', 't', 'The first poll of the range at which the request had the statement with this combination.'], ['last_seen', 't', 'The last such poll.'], ...qplanAttribute.slice(5)]),
  warnings: resultSet('The warnings of the query optimizer in the plans of the requests captured, found within the range: one row per warning and object it names. Ordered by warning, then by the number of statements, the greatest first. ' + QA_LIMITS, [...warningCols, ...qplanAttribute.slice(12, 20),
    ['statements', 'i', 'The statements whose plans had the warning in the range.'], ['qplans', 'i', 'The query plans that had it.'], ['first_seen', 't', 'The first poll at which a request captured had it.'], ['last_seen', 't', 'The last poll at which one had.']]),
  warningStatements: resultSet('The statements of each warning of warnings, the latest seen first; top rows at most.', [...warningCols,
    ['sqltextid', 'i', 'A statement whose plan had the warning, for text and statement.'], ['text_leading', 's?', 'The leading text of that statement.'], ['qplans', 'i', 'Its query plans that had the warning.'], ['first_seen', 't', 'The first poll at which a request captured had the statement with the warning.'], ['last_seen', 't', 'The last poll at which one had.']]),
  hierMissing: resultSet('The missing index recommendations of SQL Server for the requests of the lanes: for a query the request had at a poll of the range at which it was blocked or a top blocker. Ordered by request and statement, then by avg_user_impact, the greatest first. One row per request and recommendation: a recommendation shared by many requests is repeated for each of them. ' + MI_LIMITS, [['request_id', 'i', 'The request of a lane.'], ...missingIndex]),
  statement: resultSet('One row: the statement and its totals in the range.', [
    ['sqltextid', 'i', 'The statement.'],
    ['text', 's?', 'The text of the statement: its template where SqlBLT parsed it (literals replaced), else the text as captured.'],
    ['text_leading', 's?', 'The leading text of the statement.'],
    ['requests', 'i', 'The distinct requests that ran the statement in the range.'],
    M.samples, M.observed_s, M.wait_ms, M.child_wait_ms, M.child_wait_ms_max,
    ['first_hour', 't?', 'The first hour of the range in which the statement has samples.'],
    ['last_hour', 't?', 'The last hour of the range in which the statement has samples.']
  ]),
  statementRequests: resultSet('The requests that ran the statement in the range, at most top of them, ordered by wait.', [
    ['request_id', 'i', 'The request, for request.'],
    ['request', 's?', 'The request as shown: the session id, @, and the start of the request as yyyy-MM-dd HH:mm:ss.fff (? when the start is not known).'],
    ['session_id', 'i?', 'The session of the request.'],
    ['request_start', 't?', 'The start of the request.'],
    ['first_now', 't?', 'The first poll at which the request was seen.'],
    ['last_now', 't?', 'The last poll at which the request was seen.'],
    ['roles', 's', 'The roles the request had with this statement in the range: the letters of B blocked, T top blocker, L long running.'],
    M.samples, M.observed_s, M.wait_ms, M.wait_ms_max, M.elapsed_ms_max, M.child_wait_ms, M.child_wait_ms_max, M.cpu_ms, M.logical_reads,
    ['database', 's?', 'The database of the request.'],
    ['application', 's?', 'The application (program name) of the session.'],
    ['host', 's?', 'The host of the session.'],
    ['login', 's?', 'The login of the session.']
  ]),
  request: resultSet('One row: the request and its last statement.', [
    ['request_id', 'i', 'The request.'],
    ['session_id', 'i', 'The session of the request.'],
    ['last_req_start_time', 't?', 'The start of the request.'],
    ['first_now', 't?', 'The first poll at which the request was seen.'],
    ['last_now', 't?', 'The last poll at which the request was seen.'],
    ['sqltextid_first', 'i?', 'The statement of the request at its first poll.'],
    ['sqltextid_last', 'i?', 'The statement of the request at its last poll.'],
    ['qplanid_last', 'i?', 'The query plan of the request at its last poll, for plan.'],
    ['request', 's?', 'The request as shown: the session id, @, and the start of the request as yyyy-MM-dd HH:mm:ss.fff (? when the start is not known).'],
    ['text', 's?', 'The text of the last statement: its template where SqlBLT parsed it, else the text as captured.'],
    ['text_leading', 's?', 'The leading text of the last statement.'],
    ['text_first_leading', 's?', 'The leading text of the first statement.']
  ]),
  requestRoles: resultSet('The totals of the request in each role it had.', [
    ['blt', 's', 'The role: B blocked, T top blocker, L long running.'],
    M.samples,
    ['polls_present', 'i', 'The polls at which the request was sampled in that role.'],
    M.observed_s, M.wait_ms, M.wait_ms_max, M.elapsed_ms_max, M.child_wait_ms, M.child_wait_ms_max, M.cpu_ms, M.logical_reads,
    ['first_hour', 't?', 'The first hour in which the request has samples in that role.'],
    ['last_hour', 't?', 'The last hour in which the request has samples in that role.']
  ]),
  requestSamples: resultSet('The samples of the request, poll by poll in time order, while SqlBLT retains them; at most maxSamples.', [
    ['now', 't', 'The poll.'],
    ['BLT', 's', 'The role of the request at the poll: B blocked, T top blocker, L long running.'],
    ['session_id', 'i', 'The session.'],
    ['blocked', 'i?', 'The session that blocked this one at the poll.'],
    ['topblock', 'i?', 'The session of the top blocker of its blocking chain at the poll.'],
    ['status', 's?', 'The status of the request.'],
    ['session_status', 's?', 'The status of the session.'],
    ['command', 's?', 'The command of the request.'],
    ['wait_type', 's?', 'The wait type.'],
    ['wait_time_ms', 'i?', 'The wait time of the request at the poll, in milliseconds.'],
    ['req_wait_ms_inc', 'i?', 'The wait of the request within the poll window, in milliseconds.'],
    ['elapsed_ms', 'i?', 'The elapsed time of the request at the poll, in milliseconds.'],
    ['child_wait_ms', 'i?', 'The sum of the wait times, at the poll, of the requests this one blocks, directly or through other blocked requests, in milliseconds.'],
    ['child_wait_ms_inc', 'i?', 'The wait of those requests within the poll window, in milliseconds.'],
    ['database', 's?', 'The database of the connection.'],
    ['application', 's?', 'The application (program name) of the session.'],
    ['host', 's?', 'The host of the session.'],
    ['login', 's?', 'The login of the session.'],
    ['resource_type', 's?', 'The type of the resource waited for.'],
    ['object', 's?', 'The object waited for, as database.schema.object; for a lock on a database, the database alone; for a latch on a page that belongs to no object, the database and the kind of page.'],
    ['open_trans', 'i?', 'The open transactions of the session.'],
    ['req_cpu_ms_inc', 'i?', 'The CPU time the request used within the poll window, in milliseconds.'],
    ['req_logical_reads_inc', 'i?', 'The logical reads of the request within the poll window.'],
    ['req_phys_reads_inc', 'i?', 'The physical reads of the request within the poll window.'],
    ['req_writes_inc', 'i?', 'The writes of the request within the poll window.'],
    ['sqltextid', 'i?', 'The statement of the request at the poll, for text.'],
    ['qplanid', 'i?', 'The query plan of the request at the poll, for plan.'],
    ['text_leading', 's?', 'The leading text of that statement.'],
    ['window_ms', 'i?', 'The poll window: the milliseconds since the previous poll.']
  ]),
  text: resultSet('One row: the text of the statement.', [
    ['sqltextid', 'i', 'The statement.'],
    ['text', 's?', 'The text: the template where SqlBLT parsed the statement (literals replaced), else the text as captured.'],
    ['text_leading', 's?', 'The leading text of the statement.'],
    ['source', 's', 'template or raw: which of the two text holds.']
  ]),
  plan: resultSet('One row: the query plan.', [
    ['qplanid', 'i', 'The query plan.'],
    ['source', 's', 'raw: the plan as captured, with its estimates and literal values; template: the parsed plan, with estimates set to 0 and literals masked.'],
    ['plan_xml', 's?', 'The showplan XML.']
  ]),
  metrics: resultSet('The dictionary of the metrics SqlBLT samples.', [
    ['metric_id', 'i', 'The metric: the m of a key.'],
    ['name', 's', 'The name of the metric.'],
    ['category', 's?', 'The category of the metric.'],
    ['kind', 's', 'G gauge, D delta or A average: how the series of the metric is read (see series).'],
    ['unit', 's?', 'The unit of the metric.'],
    ['per_database', 'b', 'The metric is sampled per database: its series has one scope per database.'],
    ['enabled', 'b', 'The metric is collected.'],
    ['shown', 'b', 'The metric is in the default band of the Portal.'],
    ['sort_order', 'i?', 'The order of the metric in the Portal.'],
    ['description', 's?', 'What the metric measures.']
  ]),
  scopes: resultSet('The scopes of the metrics that are sampled per database.', [
    ['scope_id', 'i', 'The scope: the s of a key.'],
    ['name', 's', 'The database.']
  ]),
  metricSeries: resultSet('The series of the keys asked for, per time bucket of the grain; empty without keys or without a range.', [
    ['metric_id', 'i', 'The metric.'],
    ['scope_id', 'i', 'The scope asked for; -1: every scope of the metric summed.'],
    ['t', 't', 'The time bucket: the poll at the grain base, else the start of the minute, hour or day.'],
    ['samples', 'i', 'The samples in the bucket.'],
    ['seconds', 'i?', 'The seconds the samples of the bucket cover.'],
    ['value_sum', 'n?', 'The sum of the sampled values. For a delta (kind D) the rate per second is value_sum / seconds; for a gauge or an average (kinds G and A) the mean is value_sum / samples.'],
    ['value_min', 'n?', 'The least sampled value.'],
    ['value_max', 'n?', 'The greatest sampled value.']
  ])
};

// ---- parts shared by the operations
const ref = name => ({ $ref: '#/components/schemas/' + name });
const json = schema => ({ content: { 'application/json': { schema } } });
const responses = {
  BadRequest: { description: 'The request could not be carried out: the message says why (a parameter, a refused login, an error of SQL Server).', ...json(ref('Error')) },
  Unauthorized: { description: 'Not authenticated, or the connection is not held any more. error is "not connected" when the server no longer holds the connection of the id (not used for 240 minutes, or the server was restarted): connect and open again, then repeat the call.', ...json(ref('Error')) }
};
const errors = { '400': { $ref: '#/components/responses/BadRequest' }, '401': { $ref: '#/components/responses/Unauthorized' } };
// the result sets are schemas of their own
const rsName = { names: 'Names', rows: 'TopXRows', series: 'TopXSeries', reportTotals: 'TopXTotals', reportMissing: 'TopXMissingIndexes', lanes: 'TimelineLanes', segments: 'TimelineSegments', hierTotals: 'TimelineTotals', hierMissing: 'TimelineMissingIndexes', reportAttributes: 'TopXQPlanAttributes', hierAttributes: 'TimelineQPlanAttributes', warnings: 'Warnings', warningStatements: 'WarningStatements', statement: 'Statement', statementRequests: 'StatementRequests', request: 'Request', requestRoles: 'RequestRoles', requestSamples: 'RequestSamples', text: 'Text', plan: 'Plan', metrics: 'Metrics', scopes: 'MetricScopes', metricSeries: 'MetricSeries' };
const R = {}; for (const k of Object.keys(RS)) { if (!rsName[k]) throw new Error('no name for the result set ' + k); R[k] = ref(rsName[k]); }
const instanceId = { name: 'id', in: 'query', required: true, description: 'The id of the connection to the instance, as connect returned it.', schema: { type: 'string' } };
const databaseId = { name: 'id', in: 'query', required: true, description: 'The id of the open database, as open returned it.', schema: { type: 'string' } };
const time = description => ({ type: 'string', description: description + ' ' + TIME, examples: ['2026-11-24T08:00:00.000'] });
const idList = description => ({ type: 'object', description, properties: { ids: { type: 'array', items: { type: 'integer' }, description: 'The ids, as names returns them (statements: sqltextids). An empty list is no filter.' }, exclude: { type: 'boolean', default: false, description: 'true: every value but these.' } } });
const textFilters = where => ({ type: 'array', maxItems: 10, description: 'Filters on the text of the statement' + where + ': up to ten, all of which must hold (they are joined by AND, with each other and with statements). Each is a text found at the start of, within or at the end of the statement\'s text; exclude true leaves out the statements it matches. The comparison ignores case, takes a line break or a tab for a space and, at the start and the end, ignores spaces. The top is taken after the filters, so the number of rows asked for is kept. The database needs SqlBLT 20261128.1.1 or later (sqlblt_version of open and state): an earlier one answers 400 with that reason.',
  items: { type: 'object', required: ['text'], properties: { text: { type: 'string', maxLength: 200, description: 'The text looked for, as it is written: % and _ are no wildcards. A filter without a text is none.', examples: ['BACKUP '] }, op: { type: 'string', enum: ['starts', 'contains', 'ends'], default: 'contains', description: 'Where the text is looked for: at the start of the statement, anywhere in it, or at its end.' }, exclude: { type: 'boolean', default: false, description: 'true: the statements that match are left out.' } } } });
const meta = ref('Meta');
const metaSchema = { type: 'object', description: 'About the call.', properties: { query_ms: { type: 'integer', description: 'The milliseconds SQL Server took.' }, from: time('report and hierarchies: the start of the range as sent.'), to: time('report and hierarchies: the end of the range as sent; a to without milliseconds is taken to the end of its second (.997).'), server: { type: 'string', description: 'report and hierarchies: the name of the instance.' }, database: { type: 'string', description: 'report and hierarchies: the database.' }, generated: { type: 'string', description: 'report and hierarchies: when the server answered, by its own clock.' }, grain: { type: 'string', description: 'metrics only: the grain used.' } } };
const stateSchema = {
  app: { type: 'string', description: 'The version of the server.' },
  database: { type: 'string', description: 'The database.' },
  server: { type: 'string', description: 'The name of the SQL Server instance (@@servername).' },
  polls: { type: 'integer', description: 'The polls the capture holds.' },
  versions: { type: 'string', description: 'The SqlBLT versions that collected the polls held.' },
  from: { ...time('The first poll the capture holds.'), type: ['string', 'null'] },
  to: { ...time('The last poll the capture holds.'), type: ['string', 'null'] },
  procedures: { type: 'integer', description: 'The report procedures the database holds.' },
  proc_version: { type: ['string', 'null'], description: 'The version of the report procedures of the database.' },
  script_version: { type: 'string', description: 'The SqlBLT version whose report procedures the server needs.' },
  sqlblt_version: { type: ['string', 'null'], description: 'The SqlBLT version installed in the database.' },
  sqlblt_required: { type: 'string', description: 'The SqlBLT version from which the reports are complete.' },
  aggregation: { type: 'boolean', description: 'The database holds the aggregates the TopX report reads.' },
  agg_from: { ...time('The first hour the aggregates hold.'), type: ['string', 'null'] },
  agg_to: { ...time('The last hour the aggregates hold.'), type: ['string', 'null'] },
  aggregated_to: { ...time('The last poll the aggregation has processed: the TopX report reads up to it.'), type: ['string', 'null'] },
  requests: { type: 'integer', description: 'The requests the capture has catalogued.' },
  rows_hour: { type: 'integer', description: 'The rows of the hour aggregate.' }
};

const doc = {
  openapi: '3.1.0',
  info: {
    title: 'SqlBLT API',
    version: 'v1',
    summary: 'Reads what SqlBLT logs in a SQL Server database: the blocked requests, the top blockers and the long running requests, with their statements, query plans, the warnings of the query optimizer in those plans and SQL Server\'s missing index recommendations, and the performance metrics of the instance.',
    description: [
      'SqlBLT logs, in a database of a SQL Server instance, the requests that are blocked (B), the top blockers (T: the head of a blocking chain) and the long running requests that are not involved in blocking (L), with their statements, their query plans and the missing index recommendations that SQL Server holds for their queries. It samples the instance at every poll (installed by default, every 10 seconds, but configurable by changing the collection SQLAgent Job schedule), aggregates the samples by minute, hour and day, and samples performance metrics of the instance. This API reads that data, for the SqlBLT Portal and for any other program. It changes no database and runs no statement that a caller supplies.',
      '',
      'HOW TO CALL',
      '1. POST connect with the server name and the authentication. The answer holds the id of the connection to the instance.',
      '2. GET databases?id=<that id>. The databases with sqlblt true hold SqlBLT.',
      '3. POST open?id=<that id>&database=<name>. The answer holds the id of the open database, and from and to: the first and last poll the capture holds. Choose the range of a report within them.',
      '4. With the id of the open database: report (the TopX report: the top statements, or other groups, of any of the roles B, T and L, ranked by wait, elapsed time or child wait, with SQL Server\'s missing index recommendations for its statements), hierarchies (the Timeline report: the top blockers and the requests blocked under them, with the missing index recommendations for their queries), warnings (the warnings of the query optimizer in the plans of the range), names (the values a filter takes), statement, request, text, plan, metrics, state.',
      '5. POST close and POST disconnect when done.',
      'The parameter id names the connection to the instance in databases, open and disconnect, and the open database in every other operation.',
      '',
      'WHAT THE DATA ANSWERS, AND HOW. An analysis of a database covers all three roles, the missing index recommendations and the warnings of the query optimizer; each question below is one call or a few.',
      '- Which blocking cost most, and how it unfolded: hierarchies over the range; then request with the top_request_id of a lane, for the top blocker poll by poll (see the term idle top blocker).',
      '- What was blocked: report with blt "B" (measure wait), split by statement, and by database, wait type or resource type.',
      '- Who causes the blocking: report with blt "T" and measure "child", split by statement, and by application, host or login.',
      '- Which requests run long without being involved in blocking: report with blt "L" and measure "elapsed", split by statement, and by application, database, host or login.',
      '- Which statements SQL Server recommends an index for: the result set missing_indexes of every report split by statement, whatever its roles (run one with blt "L" for the long running statements), and of hierarchies for the blocked requests and the top blockers. Read it whenever it is returned.',
      '- Which columns have no statistics, which conversions keep SQL Server from an index seek, which filtered indexes a parameterised statement cannot use, and which statements join without a join predicate: warnings over the range, for every plan captured; the result set qplan_attributes of a report split by statement, and of hierarchies, gives the same for the statements and requests of that report. Read it whenever it is returned.',
      '- When it happens: series of report gives the measure of each row per time bucket, and totals the whole range; grain "day" shows the trend over days, grain "hour" with hours and weekdays the pattern over the day and the week.',
      '- One statement or one request in detail: statement, request, text, plan.',
      '- The load of the instance at the same time: metrics.',
      '',
      'WHAT IS LOGGED. At each poll SqlBLT keeps a blocking hierarchy (its top blocker, T, and the requests blocked under it, B) when one of its blocked requests has waited longer than the setting WaitTimeFilterMS of SqlBLT.Collect (installed: 10 milliseconds). It logs as long running (L) every other request of a user session that started more than WaitTimeFilterMS before the poll, except those of SqlBLT itself and those that wait by design (WAITFOR, Service Broker, Extended Events, SQL Server Profiler, Database Mail, the resource monitor). The setting is a row of SqlBLT.config_setting and may differ from one installation to another. A request that is none of these at any poll leaves no row: the absence of a program or of a statement from the data is not evidence that it did not run.',
      '',
      'AUTHENTICATION. GET version tells the mode of a server once the caller is authenticated; which of the three applies is a property of the installation.',
      '- The direct app (the executable started by a user on the user\'s own computer; version.auth is empty): every call carries the header Authorization: Bearer <key>, the key of the direct app. The user copies it from the API window of the Portal\'s page.',
      '- A server hosted with Windows authentication (version.auth is windows): HTTP Negotiate (Kerberos or NTLM) as the Windows account the program runs under. On a published server (version.published true) a POST also carries the header Origin with the public address of the server.',
      '- A server hosted with OpenID Connect (version.auth is oidc): Authorization: Bearer <access token>, an access token of the customer\'s identity provider issued for the audience of this API. At most 4 requests of one caller run at a time; a request above that is answered 429.',
      '',
      'WHAT A CALLER MAY READ is decided by SQL Server, by the account of the connection: with auth sql the SQL login the caller supplies, with auth windows the Windows account of the caller, with auth service the account of the server. The account needs membership of the database role SqlBLT_Reader in the database.',
      '',
      'RESULTS. Every result set of a report is an object {"cols": [...], "rows": [[...], ...]}: cols names the columns, and each row is an array of values in that order. Times are those of the clock of the SQL Server instance, as yyyy-MM-ddTHH:mm:ss.fff, without a time zone. Two instances may run on different clocks and time zones: align their times before comparing those of two databases. null stands for no value.',
      '',
      'ERRORS. An error is answered with an HTTP status of 400 or above and {"error": "<message>"}. 401 with the error "not connected" means that the server no longer holds the connection of the id: connect and open again, then repeat the call.',
      '',
      'TERMS',
      '- request: one request of a session, identified by request_id and shown as "<session id> @ <start of the request>".',
      '- statement: a statement text, identified by sqltextid. SqlBLT stores it as a template, with its literals replaced, where it parsed the statement.',
      '- sample: the row SqlBLT logs for a request at one poll. poll window: the time since the previous poll.',
      '- leading text (text_leading): the first 2,048 characters of the text of a statement, so the whole text of a shorter one; text returns the whole text.',
      '- wait: the wait of a request within the poll windows. child wait: the wait of the requests that a request blocks, directly or through other blocked requests. A top blocker with a large child wait is the cause of much blocking.',
      '- idle top blocker: a top blocker whose session holds locks in an open transaction while it waits for its client: in the samples of request, session_status sleeping, command AWAITING COMMAND and open_trans 1 or more. Its statement is the last one the session ran, not necessarily the one that took the locks; the blocking lasts as long as the application keeps the transaction open.',
      '- missing index recommendation: an index that SQL Server itself recommends for a query (the missing index views, or the MissingIndexes element of the query plan), stored by SqlBLT with the statement. Its figures are SQL Server\'s estimates.'
      , '- warning of the query optimizer: what SQL Server records in the compiled plan of a statement when it finds a cause of a poor plan. PlanAffectingConvert: a type conversion affected the plan (convert_issue Seek Plan: it kept SQL Server from an index seek; the usual cause is a parameter or column of another data type). ColumnsWithNoStatistics: the optimizer had no statistics for a column and guessed. UnmatchedIndexes: a filtered index exists that the statement cannot use because it is parameterised. NoJoinPredicate: a join has no join predicate.'
      , '- plan attributes (qplan_attributes): what SqlBLT logs of a query plan besides its shape: those warnings, and whether the plan is forced (use_plan), its plan guide, why it is serial, its cardinality estimation model and why its optimization ended early. One plan may have several combinations of them over time.'
    ].join('\n')
  },
  servers: [{ url: '/api/v1', description: 'On the server that serves this description.' }],
  security: [{ bearer: [] }, { negotiate: [] }],
  tags: [{ name: 'connection', description: 'The server, an instance and a database.' }, { name: 'reports', description: 'The data of an open database.' }],
  paths: {
    '/version': { get: { operationId: 'version', tags: ['connection'], summary: 'The server: its versions, its mode and the caller.', responses: { '200': { description: 'The server.', ...json(ref('Version')) }, '401': errors['401'] } } },
    '/service': { get: { operationId: 'service', tags: ['connection'], summary: 'The service connections of the server.', description: 'The instances the server lists for every caller. Connect one with auth service and its server name.', responses: { '200': { description: 'The service connections.', ...json({ type: 'array', items: { type: 'object', properties: { key: { type: 'string' }, name: { type: 'string', description: 'The name the server gives the instance.' }, server: { type: 'string', description: 'The server name to connect.' }, auth: { type: 'string', const: 'service' } } } }) }, '401': errors['401'] } } },
    '/connect': { post: { operationId: 'connect', tags: ['connection'], summary: 'Connects a SQL Server instance.', description: 'The credential is sent once, here: the calls that follow carry the id of the connection. The connection belongs to the caller who opened it.', requestBody: { required: true, ...json(ref('ConnectRequest')) },
      responses: { '200': { description: 'Connected.', ...json({ type: 'object', required: ['id', 'server'], properties: { id: { type: 'string', description: 'The id of the connection to the instance: for databases, open and disconnect.' }, app: { type: 'string', description: 'The version of the server.' }, server: { type: 'string', description: 'The name of the instance (@@servername).' }, remembered: { type: 'string', description: 'With remember true: the password, sealed by the server, for the caller to keep and send as remembered.' } } }) },
        '400': { description: 'Not connected: the message says why. credential true: SQL Server refused the login or its password.', ...json(ref('Error')) }, '401': errors['401'], '429': { description: 'Too many SQL logins of the caller were refused: the message says when the next attempt can be made.', ...json(ref('Error')) } } } },
    '/databases': { get: { operationId: 'databases', tags: ['connection'], summary: 'The databases of a connected instance.', parameters: [instanceId], responses: { '200': { description: 'The databases the account of the connection can see.', ...json({ type: 'object', properties: { databases: { type: 'array', items: { type: 'object', properties: { name: { type: 'string' }, sqlblt: { type: ['boolean', 'null'], description: 'The database holds SqlBLT; null where that cannot be seen (Azure SQL Database).' }, access: { type: 'boolean', description: 'The account of the connection can use the database.' } } } }, error: { type: 'string', description: 'Why the list is empty, when the databases could not be listed.' } } }) }, '401': errors['401'] } } },
    '/open': { post: { operationId: 'open', tags: ['connection'], summary: 'Opens a database of a connected instance.', parameters: [instanceId, { name: 'database', in: 'query', required: true, description: 'The name of the database.', schema: { type: 'string' } }],
      responses: { '200': { description: 'The database is open.', ...json({ allOf: [ref('State')], type: 'object', required: ['id', 'database'], properties: { id: { type: 'string', description: 'The id of the open database: for the reports, state and close.' } } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/state': { get: { operationId: 'state', tags: ['connection'], summary: 'The state of an open database, read again.', description: 'The range of the capture moves while SqlBLT collects: read it again before a report over the latest time.', parameters: [databaseId], responses: { '200': { description: 'The state.', ...json(ref('State')) }, '400': errors['400'], '401': errors['401'] } } },
    '/close': { post: { operationId: 'close', tags: ['connection'], summary: 'Closes an open database.', parameters: [databaseId], responses: { '200': { description: 'Closed.', ...json({ type: 'object', properties: { closed: { type: 'boolean' } } }) }, '401': errors['401'] } } },
    '/disconnect': { post: { operationId: 'disconnect', tags: ['connection'], summary: 'Disconnects an instance and closes its open databases.', parameters: [instanceId], responses: { '200': { description: 'Disconnected.', ...json({ type: 'object', properties: { disconnected: { type: 'boolean' }, closed: { type: 'integer', description: 'The open databases that were closed.' } } }) }, '401': errors['401'] } } },
    '/names': { get: { operationId: 'names', tags: ['reports'], summary: 'The values a filter takes, in a range.', description: 'The databases, applications, hosts, logins, wait types and resource types seen in the range, each with its id. A filter of report or hierarchies takes those ids.', parameters: [databaseId, { name: 'from', in: 'query', description: 'The start of the range; without it the first hour of the aggregates. ' + TIME, schema: { type: 'string' } }, { name: 'to', in: 'query', description: 'The end of the range; without it the last hour of the aggregates. ' + TIME, schema: { type: 'string' } }],
      responses: { '200': { description: 'The values.', ...json({ type: 'object', properties: { names: R.names } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/report': { post: { operationId: 'report', tags: ['reports'], summary: 'The TopX report: the top statements, or other groups, by wait, elapsed time or child wait, with their missing index recommendations.', description: 'The requests of the range are filtered, grouped by the dimensions split on, and ranked by the measure. With only from and to given, it returns the top 10 pairs of statement and role by total wait; the long running requests wait little, so rank them apart (blt "L", measure "elapsed"). The report reads whole time buckets of the grain: every bucket that begins at or after the start of the bucket that holds from, and at or before to. A range that is to be exact begins and ends on bucket boundaries; the grain minute comes closest. The report reads the aggregates, which trail the capture by up to the interval of the aggregation (installed by default, every 10 minutes, but configurable by changing the aggregation SQLAgent Job schedule): what was captured after aggregated_to of state is not in the report yet.', parameters: [databaseId], requestBody: { required: true, ...json(ref('ReportRequest')) },
      responses: { '200': { description: 'The report.', ...json({ type: 'object', required: ['rows', 'series', 'totals'], properties: { rows: R.rows, series: R.series, totals: R.reportTotals, missing_indexes: R.reportMissing, qplan_attributes: R.reportAttributes, meta } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/hierarchies': { post: { operationId: 'hierarchies', tags: ['reports'], summary: 'The Timeline report: the top blockers and the requests blocked under them.', description: 'The top blockers of the range, ranked by their child wait, each with the blocking hierarchy beneath it. Read from the samples themselves, between the first and the last poll that open and state return as from and to: it has no lag, and reaches back as far as SqlBLT retains the samples. The range is applied exactly, poll by poll. The filters apply to the top blockers.', parameters: [databaseId], requestBody: { required: true, ...json(ref('HierarchiesRequest')) },
      responses: { '200': { description: 'The report.', ...json({ type: 'object', required: ['lanes', 'segments', 'totals'], properties: { lanes: R.lanes, segments: R.segments, totals: R.hierTotals, missing_indexes: R.hierMissing, qplan_attributes: R.hierAttributes, meta } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/warnings': { get: { operationId: 'warnings', tags: ['reports'], summary: 'The warnings of the query optimizer in the plans of the requests captured: columns without statistics, conversions that affect a plan, filtered indexes that cannot be used, joins without a join predicate.', description: 'Every warning found within the range, whatever the role of the request, with the object it names and the number of statements and plans it was found with; then the statements of each warning. Read from what SqlBLT stored at the polls: it has no lag. A database whose SqlBLT does not provide the report is answered 400.', parameters: [databaseId, { name: 'from', in: 'query', required: true, description: 'The start of the range. ' + TIME, schema: { type: 'string' } }, { name: 'to', in: 'query', required: true, description: 'The end of the range. ' + TIME, schema: { type: 'string' } }, { name: 'top', in: 'query', description: 'The most rows of statements to return.', schema: { type: 'integer', default: 1000 } }],
      responses: { '200': { description: 'The warnings.', ...json({ type: 'object', required: ['warnings', 'statements'], properties: { warnings: R.warnings, statements: R.warningStatements } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/statement': { get: { operationId: 'statement', tags: ['reports'], summary: 'One statement: its text, its totals and the requests that ran it.', parameters: [databaseId, { name: 'sqltextid', in: 'query', required: true, description: 'The statement.', schema: { type: 'integer' } }, { name: 'from', in: 'query', description: 'The start of the range; without it the first hour of the aggregates. ' + TIME, schema: { type: 'string' } }, { name: 'to', in: 'query', description: 'The end of the range; without it the last hour of the aggregates. ' + TIME, schema: { type: 'string' } }, { name: 'top', in: 'query', description: 'The most requests to return.', schema: { type: 'integer', default: 200 } }],
      responses: { '200': { description: 'The statement.', ...json({ type: 'object', properties: { statement: R.statement, requests: R.statementRequests } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/request': { get: { operationId: 'request', tags: ['reports'], summary: 'One request: its statement, its roles and its samples poll by poll.', parameters: [databaseId, { name: 'requestId', in: 'query', required: true, description: 'The request.', schema: { type: 'integer' } }, { name: 'maxSamples', in: 'query', description: 'The most samples to return.', schema: { type: 'integer', default: 2000 } }],
      responses: { '200': { description: 'The request.', ...json({ type: 'object', properties: { request: R.request, roles: R.requestRoles, samples: R.requestSamples } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/text': { get: { operationId: 'text', tags: ['reports'], summary: 'The text of a statement.', parameters: [databaseId, { name: 'sqltextid', in: 'query', required: true, description: 'The statement.', schema: { type: 'integer' } }], responses: { '200': { description: 'The text.', ...json({ type: 'object', properties: { text: R.text } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/plan': { get: { operationId: 'plan', tags: ['reports'], summary: 'A query plan, as showplan XML.', parameters: [databaseId, { name: 'qplanid', in: 'query', required: true, description: 'The query plan: qplanid_last of request, or qplanid of a sample.', schema: { type: 'integer' } }], responses: { '200': { description: 'The plan.', ...json({ type: 'object', properties: { plan: R.plan } }) }, '400': errors['400'], '401': errors['401'] } } },
    '/metrics': { post: { operationId: 'metrics', tags: ['reports'], summary: 'The metrics of the instance: their dictionary, and the series of the metrics asked for.', description: 'Without keys the answer holds the dictionary and the scopes only: read them first, then ask for series by key.', parameters: [databaseId], requestBody: { required: true, ...json(ref('MetricsRequest')) },
      responses: { '200': { description: 'The metrics.', ...json({ type: 'object', properties: { metrics: R.metrics, scopes: R.scopes, series: R.metricSeries, meta } }) }, '400': errors['400'], '401': errors['401'] } } }
  },
  components: {
    securitySchemes: {
      bearer: { type: 'http', scheme: 'bearer', description: 'The direct app: the key of the direct app. A server hosted with OpenID Connect: an access token of the identity provider.' },
      negotiate: { type: 'http', scheme: 'negotiate', description: 'A server hosted with Windows authentication: Kerberos or NTLM as the Windows account of the caller.' }
    },
    responses,
    schemas: {
      State: { type: 'object', description: 'The state of an open database.', properties: stateSchema },
      Meta: metaSchema,
      ...Object.fromEntries(Object.keys(RS).map(k => [rsName[k], RS[k]])),
      Error: { type: 'object', required: ['error'], properties: { error: { type: 'string', description: 'The message.' }, credential: { type: 'boolean', description: 'connect: SQL Server refused the login or its password.' }, key: { type: 'boolean', description: 'The direct app: the key was not presented, or is not the key of this direct app.' } } },
      Version: { type: 'object', properties: {
        app: { type: 'string', description: 'The version of the server.' },
        script: { type: 'string', description: 'The SqlBLT version whose report procedures the server needs.' },
        hosted: { type: 'boolean', description: 'false: the direct app. true: a hosted server.' },
        impersonate: { type: 'boolean', description: 'Hosted: auth windows connects to SQL Server as the Windows account of the caller.' },
        windows_account: { type: ['string', 'null'], description: 'Present on a server hosted with OpenID Connect where impersonate is true: the Active Directory account, by its user principal name, as which auth windows connects for this caller; null when the identity provider names no such account for the caller, who then connects with auth sql or auth service.' },
        iis: { type: 'boolean' }, service: { type: 'boolean' },
        service_connections: { type: 'integer', description: 'The service connections the server lists.' },
        group: { type: ['string', 'null'], description: 'The Windows group the callers must belong to.' },
        user: { type: ['string', 'null'], description: 'The caller, as the server knows it.' },
        auth: { type: 'string', enum: ['', 'windows', 'oidc'], description: 'How callers are authenticated: empty in the direct app (the key), windows, or oidc (OpenID Connect).' },
        published: { type: 'boolean', description: 'The server is published under a public address.' },
        remember: { type: 'boolean', description: 'connect accepts remember and remembered.' } } },
      ConnectRequest: { type: 'object', examples: [{ server: 'SQLPROD01', auth: 'windows' }, { server: 'SQLPROD01', auth: 'sql', user: 'blt_reader', password: '...' }], properties: {
        server: { type: 'string', description: 'The server name: an instance name, host\\instance or host,port. Without it the local instance of the server.', default: '.' },
        auth: { type: 'string', enum: ['windows', 'sql', 'service'], default: 'windows', description: 'windows: as the Windows account of the caller (the direct app: the user who runs it; hosted: only where version.impersonate is true, and with OpenID Connect as the Active Directory account of version.windows_account). sql: as a SQL login, with user and password. service: as the account of the server, for the instances service lists.' },
        user: { type: 'string', description: 'auth sql: the login.' },
        password: { type: 'string', description: 'auth sql: the password. It is held in the memory of the server for the connection only.' },
        remember: { type: 'boolean', description: 'auth sql: the answer also returns the password sealed by the server, for the caller to keep.' },
        remembered: { type: 'string', description: 'auth sql: a sealed password, in place of password.' } } },
      ReportRequest: { type: 'object', required: ['from', 'to'], examples: [{ from: '2026-11-24T00:00:00.000', to: '2026-11-24T23:59:59.000' }, { from: '2026-11-24T00:00:00.000', to: '2026-11-24T23:59:59.000', top: 5, blt: 'B', split: { statement: true, blt: false, database: true }, filters: { databases: { ids: [12], exclude: false } } }, { from: '2026-11-24T00:00:00.000', to: '2026-11-24T23:59:59.000', filters: { statementText: [{ text: 'BACKUP ', op: 'starts', exclude: true }] } }], properties: {
        from: time('The start of the range.'), to: time('The end of the range.'),
        grain: { type: 'string', enum: ['minute', 'hour', 'day'], default: 'hour', description: 'The time buckets of series, and the aggregate the report reads. The buckets are read whole: see the operation.' },
        top: { type: 'integer', default: 10, minimum: 1, maximum: 1000, description: 'The number of rows.' },
        measure: { type: 'string', enum: ['wait', 'elapsed', 'child'], default: 'wait', description: 'What is ranked: wait (the wait of the requests), elapsed (the time they were observed) or child (the wait of the requests blocked under them); all in milliseconds.' },
        aggregate: { type: 'string', enum: ['total', 'avg', 'min', 'max'], default: 'total', description: 'The rows are ordered by the total of the measure, or by its average, least or greatest per request.' },
        descending: { type: 'boolean', default: true },
        blt: { type: 'string', default: 'BTL', description: 'The roles kept: the letters of B blocked, T top blocker, L long running. "B" alone ranks what was blocked; "T" alone ranks the top blockers (use measure child); "L" alone ranks the long running requests (use measure elapsed).' },
        split: { type: 'object', description: 'The dimensions a row is grouped by. By default: statement and role.', properties: { statement: { type: 'boolean', default: true }, blt: { type: 'boolean', default: true }, database: { type: 'boolean', default: false }, application: { type: 'boolean', default: false }, host: { type: 'boolean', default: false }, login: { type: 'boolean', default: false }, waitType: { type: 'boolean', default: false }, resourceType: { type: 'boolean', default: false } } },
        filters: { type: 'object', description: 'The filters: lists of ids, each with an exclude flag, and statementText, on the text of the statement.', properties: { statements: idList('By statement (sqltextid).'), databases: idList('By database.'), applications: idList('By application.'), hosts: idList('By host.'), logins: idList('By login.'), waitTypes: idList('By wait type.'), resourceTypes: idList('By resource type.'), statementText: textFilters('') } },
        hours: { type: 'object', description: 'A filter by hour of day, on the start of the time bucket; ignored at the grain day.', properties: { mode: { type: 'string', enum: ['all', 'include', 'exclude'], default: 'all' }, from: { type: 'string', description: 'HH:mm', examples: ['08:00'] }, to: { type: 'string', description: 'HH:mm; a range may pass midnight.', examples: ['18:00'] } } },
        weekdays: { type: 'integer', default: 127, description: 'The weekdays kept, as a sum: 1 Sunday, 2 Monday, 4 Tuesday, 8 Wednesday, 16 Thursday, 32 Friday, 64 Saturday.' } } },
      HierarchiesRequest: { type: 'object', required: ['from', 'to'], examples: [{ from: '2026-11-24T00:00:00.000', to: '2026-11-24T23:59:59.000', top: 5 }], properties: {
        from: time('The start of the range.'), to: time('The end of the range.'),
        top: { type: 'integer', default: 10, minimum: 1, maximum: 1000, description: 'The number of top blockers.' },
        filters: { type: 'object', description: 'The filters, applied to the top blockers.', properties: { statements: idList('By statement (sqltextid).'), databases: idList('By database.'), applications: idList('By application.'), hosts: idList('By host.'), logins: idList('By login.'), statementText: textFilters(' of the top blocker') } } } },
      MetricsRequest: { type: 'object', examples: [{}, { from: '2026-11-24T08:00:00.000', to: '2026-11-24T09:00:00.000', grain: 'minute', keys: [{ m: 1 }, { m: 40, s: 7 }] }], properties: {
        from: time('The start of the range.'), to: time('The end of the range.'),
        grain: { type: 'string', enum: ['base', 'minute', 'hour', 'day'], default: 'minute', description: 'base: the samples as collected; else their aggregates.' },
        keys: { type: 'array', description: 'The series asked for.', items: { type: 'object', required: ['m'], properties: { m: { type: 'integer', description: 'metric_id of the dictionary.' }, s: { type: 'integer', default: -1, description: 'scope_id of scopes, for a metric sampled per database; -1: every scope summed.' } } } } } }
    }
  }
};

// written compactly and readably: a value stays on one line while that line is short, so that each column of a result set has
// its own line and a program that reads the description reads little white space
function fmt(v, ind) {
  const flat = JSON.stringify(v);
  if (v === null || typeof v !== 'object' || flat.length <= 170) return flat;
  const pad = ' '.repeat(ind + 1), end = '\n' + ' '.repeat(ind);
  if (Array.isArray(v)) return '[\n' + v.map(x => pad + fmt(x, ind + 1)).join(',\n') + end + ']';
  return '{\n' + Object.entries(v).map(([k, x]) => pad + JSON.stringify(k) + ': ' + fmt(x, ind + 1)).join(',\n') + end + '}';
}
const out = path.join(__dirname, '..', 'SqlBLTPortal', 'openapi.json');
fs.writeFileSync(out, fmt(doc, 0).replace(/\n/g, '\r\n') + '\r\n', 'utf8');
JSON.parse(fs.readFileSync(out, 'utf8'));   // what was written is JSON
// every reference has its target
for (const m of fs.readFileSync(out, 'utf8').matchAll(/"\$ref":"#\/components\/(schemas|responses)\/([A-Za-z]+)"/g)) if (!doc.components[m[1]][m[2]]) throw new Error('no ' + m[1] + ' named ' + m[2]);
const sets = Object.keys(RS).length, cols = Object.values(RS).reduce((n, r) => n + r.properties.cols.const.length, 0);
console.log('openapi.json: ' + fs.statSync(out).size + ' bytes, ' + Object.keys(doc.paths).length + ' operations, ' + sets + ' result sets, ' + cols + ' columns');
