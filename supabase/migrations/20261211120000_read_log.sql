-- Read log: how often clients actually read memory, and whether they find something.
--
-- One row per top-level read call: when, which function, which client, how many results, the
-- search mode. Never the query text, the note ids or anything else about the content.
--
-- Design:
-- * The read functions keep their names and signatures. The existing bodies move to internal
--   names (_search, _multi_search, ...); the public names become thin volatile wrappers that call
--   them and write one log row. Existing calls (execute_sql, the RPC API, scripts) do not change.
-- * Nested reads are not logged twice: multi_search runs search() per query and recent() runs
--   search(); only the outermost call is logged (transaction-local flag memohub.reading).
-- * Logging never breaks a read: in a read-only transaction (for example a read-only Supabase MCP
--   connection) nothing is written, and any error while writing is swallowed.
-- * The client: the setting memohub.client when the caller sets it in the same SQL
--   (`set local memohub.client = 'claude-code';`), else `api:<members.label>` for an RPC API
--   member, else `app:<application_name>`, else `unknown`. The guide asks clients to set it.
-- * The RPC wrappers become volatile: PostgREST runs stable functions in a read-only transaction,
--   where nothing could be logged. They are called with POST, as the contract already says.
-- * The log is telemetry, not memory: it is not part of the backup. memohub.read_stats(p_days)
--   summarizes it.

create table memohub.read_log (
  id      bigint generated always as identity primary key,
  at      timestamptz not null default now(),
  fn      text not null,
  client  text not null,
  results int,
  mode    text
);
create index read_log_at_idx on memohub.read_log (at);
alter table memohub.read_log enable row level security;
revoke all on memohub.read_log from public;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on memohub.read_log from anon, authenticated;
  end if;
end $$;

-- Who is reading. Bounded and lower case, so a stray value cannot bloat the log.
create function memohub._read_client()
returns text language plpgsql stable
set search_path = memohub, pg_catalog as $$
declare
  v text := lower(left(nullif(trim(current_setting('memohub.client', true)), ''), 40));
  v_uid uuid;
begin
  if v is not null then return v; end if;
  begin
    v_uid := auth.uid();
  exception when others then v_uid := null;
  end;
  if v_uid is not null then
    return 'api:' || coalesce((select left(m.label, 40) from members m where m.user_id = v_uid), '?');
  end if;
  v := left(nullif(trim(current_setting('application_name', true)), ''), 40);
  return coalesce('app:' || v, 'unknown');
end $$;
revoke execute on function memohub._read_client() from public;

-- true for the outermost read of the current call chain; marks the chain as reading.
create function memohub._read_begin()
returns boolean language plpgsql volatile
set search_path = memohub, pg_catalog as $$
begin
  if coalesce(current_setting('memohub.reading', true), '') = 'on' then
    return false;
  end if;
  perform set_config('memohub.reading', 'on', true);
  return true;
end $$;
revoke execute on function memohub._read_begin() from public;

-- Ends the chain and writes one row. Results: total for searches, items for arrays,
-- edges for graph, 1/0 for get.
create function memohub._read_end(p_fn text, r jsonb)
returns void language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_results int;
  v_mode    text;
begin
  perform set_config('memohub.reading', '', true);
  if current_setting('transaction_read_only') = 'on' then
    return;
  end if;
  begin
    if r is null then
      v_results := null;
    elsif jsonb_typeof(r) = 'array' then
      v_results := jsonb_array_length(r);
    elsif r->>'ok' = 'false' then
      v_results := null; v_mode := 'error';
    elsif r ? 'total' then
      v_results := (r->>'total')::int; v_mode := r->>'mode';
    elsif r ? 'edges' then
      v_results := jsonb_array_length(r->'edges');
    elsif r ? 'id' then
      v_results := 1;
    end if;
    insert into read_log (fn, client, results, mode)
    values (p_fn, _read_client(), v_results, v_mode);
  exception when others then
    null;
  end;
end $$;
revoke execute on function memohub._read_end(text, jsonb) from public;

-- Move the bodies to internal names. Grants and comments move with them.
alter function memohub.search(text, text, text, date, int, boolean) rename to _search;
alter function memohub.search(text, text, text, date, int, boolean, extensions.vector, text)
  rename to _search;
alter function memohub.multi_search(text, text[], text, text, date, int, boolean)
  rename to _multi_search;
alter function memohub.recent(text, text, int) rename to _recent;
alter function memohub.get(uuid) rename to _get;
alter function memohub.by_chat(text, boolean) rename to _by_chat;
alter function memohub.graph(text, text, int) rename to _graph;

revoke execute on function
  memohub._search(text, text, text, date, int, boolean),
  memohub._search(text, text, text, date, int, boolean, extensions.vector, text),
  memohub._multi_search(text, text[], text, text, date, int, boolean),
  memohub._recent(text, text, int), memohub._get(uuid), memohub._by_chat(text, boolean),
  memohub._graph(text, text, int)
  from public;

-- The public names, same signatures and defaults as before.
create function memohub.search(
  q                    text    default null,
  p_space              text    default null,
  p_project            text    default null,
  p_since              date    default null,
  p_limit              int     default 8,
  p_include_superseded boolean default false)
returns jsonb language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_top boolean := _read_begin();
  r jsonb := _search(q, p_space, p_project, p_since, p_limit, p_include_superseded);
begin
  if v_top then perform _read_end('search', r); end if;
  return r;
end $$;

create function memohub.search(
  q text, p_space text, p_project text, p_since date,
  p_limit int, p_include_superseded boolean,
  p_query_embedding extensions.vector, p_embedding_model text)
returns jsonb language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_top boolean := _read_begin();
  r jsonb := _search(q, p_space, p_project, p_since, p_limit, p_include_superseded,
                     p_query_embedding, p_embedding_model);
begin
  if v_top then perform _read_end('search', r); end if;
  return r;
end $$;

create function memohub.multi_search(
  q text default null, p_also text[] default null,
  p_space text default null, p_project text default null, p_since date default null,
  p_limit int default 8, p_include_superseded boolean default false)
returns jsonb language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_top boolean := _read_begin();
  r jsonb := _multi_search(q, p_also, p_space, p_project, p_since, p_limit, p_include_superseded);
begin
  if v_top then perform _read_end('multi_search', r); end if;
  return r;
end $$;

create function memohub.recent(
  p_space text default null, p_project text default null, p_limit int default 10)
returns jsonb language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_top boolean := _read_begin();
  r jsonb := _recent(p_space, p_project, p_limit);
begin
  if v_top then perform _read_end('recent', r); end if;
  return r;
end $$;

create function memohub.get(p_id uuid)
returns jsonb language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_top boolean := _read_begin();
  r jsonb := _get(p_id);
begin
  if v_top then perform _read_end('get', r); end if;
  return r;
end $$;

create function memohub.by_chat(p_chat_ref text, p_include_superseded boolean default false)
returns jsonb language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_top boolean := _read_begin();
  r jsonb := _by_chat(p_chat_ref, p_include_superseded);
begin
  if v_top then perform _read_end('by_chat', r); end if;
  return r;
end $$;

create function memohub.graph(p_type text, p_name text, p_limit int default 25)
returns jsonb language plpgsql volatile
set search_path = memohub, pg_catalog as $$
declare
  v_top boolean := _read_begin();
  r jsonb := _graph(p_type, p_name, p_limit);
begin
  if v_top then perform _read_end('graph', r); end if;
  return r;
end $$;

revoke execute on function
  memohub.search(text, text, text, date, int, boolean),
  memohub.search(text, text, text, date, int, boolean, extensions.vector, text),
  memohub.multi_search(text, text[], text, text, date, int, boolean),
  memohub.recent(text, text, int), memohub.get(uuid), memohub.by_chat(text, boolean),
  memohub.graph(text, text, int)
  from public;

-- RPC wrappers that read: volatile, so PostgREST does not run them read-only.
alter function memohub_api.search(text, text, text, date, int, boolean) volatile;
alter function memohub_api.hybrid_search(text, extensions.vector, text, text, text, date, int, boolean) volatile;
alter function memohub_api.multi_search(text, text[], text, text, date, int, boolean) volatile;
alter function memohub_api.recent(text, text, int) volatile;
alter function memohub_api.get(uuid) volatile;
alter function memohub_api.by_chat(text, boolean) volatile;
alter function memohub_api.graph(text, text, int) volatile;

-- Summary for the owner: reads per client and function, how many found something, by day.
create function memohub.read_stats(p_days int default 30)
returns jsonb language sql stable
set search_path = memohub, pg_catalog as $$
  with l as (
    select * from read_log
     where at >= now() - make_interval(days => least(greatest(coalesce(p_days, 30), 1), 3650))
  )
  select jsonb_build_object(
    'days', least(greatest(coalesce(p_days, 30), 1), 3650),
    'reads', (select count(*) from l),
    'by_client', coalesce((select jsonb_agg(jsonb_build_object(
        'client', client, 'fn', fn, 'reads', n, 'found', found, 'last_at', last_at)
        order by client, fn)
      from (select client, fn, count(*) as n, count(*) filter (where results > 0) as found,
                   max(at) as last_at
              from l group by client, fn) s), '[]'),
    'by_day', coalesce((select jsonb_agg(jsonb_build_object('day', d, 'reads', n) order by d)
      from (select (at at time zone 'UTC')::date as d, count(*) as n from l group by 1) s), '[]')
  )
$$;
revoke execute on function memohub.read_stats(int) from public;
