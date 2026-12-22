create or replace function realtime.check_rls_batch (
  entity    regclass,
  row_sets  text[],
  check_ids integer[],
  roles     text[],
  claims    text[],
  set_ids   integer[],
  subs      text[]
)
  returns table (
    check_idx integer,
    visible   integer[]
  )
  language plpgsql
  set jit to 'off'
  AS $function$
declare
  entity_schema name;
  entity_name name;
  pk_keys text;
  pk_match text;
  stmt text;
  stmt_name text;
  total int = coalesce(cardinality(check_ids), 0);
  result int[];
  cur_role text;
  chk_role text;
  chk_claims text;
  claim_settings boolean = subs is not null;
  cur_sub text;
  chk_sub text;
  ok_idx int[] = '{}';
  ok_vis text[] = '{}';
begin
  -- A missing role or claims would run the check as the calling role, which bypasses RLS.
  if total <> coalesce(cardinality(roles), 0) or total <> coalesce(cardinality(claims), 0)
     or total <> coalesce(cardinality(set_ids), 0)
     or (claim_settings and total <> coalesce(cardinality(subs), 0)) then
    raise exception 'realtime.check_rls_batch: check arrays differ in length';
  end if;

  select n.nspname, c.relname
    into entity_schema, entity_name
    from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where c.oid = entity;

  -- bytea arrives as bare hex, which a plain cast would read as escape format.
  select string_agg(
           case when a.atttypid = 'bytea'::regtype
             then format('decode(r.k ->> %L, ''hex'') as k_%s', a.attname, a.attnum)
             else format('(r.k ->> %L)::%s as k_%s', a.attname, format_type(a.atttypid, a.atttypmod), a.attnum)
           end,
           ', '),
         string_agg(format('t.%I = k.k_%s', a.attname, a.attnum), ' and ')
    into pk_keys, pk_match
  from pg_catalog.pg_index i
  join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
  where i.indrelid = entity and i.indisprimary;

  if pk_match is null then
    raise exception 'relation % has no primary key', entity;
  end if;

  -- Under RLS the planner only uses the pkey index for leakproof conditions and `->>` is not,
  -- so keys are cast before the join.
  stmt = format(
    'with k as materialized (select r.i, %s from jsonb_to_recordset($1) as r(i int, k jsonb)) '
    'select coalesce(array_agg(k.i), ''{}'') from k cross join lateral (select 1 from %I.%I t where %s limit 1) x',
    pk_keys, entity_schema, entity_name, pk_match
  );
  -- The name follows the text, so a changed key or a renamed table gets a new statement.
  stmt_name = 'realtime_rls_' || md5(stmt);

  if not exists (select 1 from pg_catalog.pg_prepared_statements where name = stmt_name) then
    execute format('prepare %I(jsonb) as %s', stmt_name, stmt);
  end if;

  -- No FOR over a query, so no cursor stays open while the role changes. Array elements go into
  -- variables first: an array PERFORM reads is copied whole on every call.
  begin
    for i in 1 .. total loop
        chk_role = roles[i];
        chk_claims = claims[i];

        if cur_role is distinct from chk_role then
          perform set_config('role', chk_role, true);
          cur_role = chk_role;
          if claim_settings then
            perform set_config('request.jwt.claim.role', cur_role, true);
          end if;
        end if;

        if claim_settings then
          chk_sub = coalesce(subs[i], '');

          if cur_sub is distinct from chk_sub then
            perform set_config('request.jwt.claim.sub', chk_sub, true);
            cur_sub = chk_sub;
          end if;
        end if;

        perform set_config('request.jwt.claims', chk_claims, true);
        execute format('execute %I(%L)', stmt_name, row_sets[set_ids[i] + 1]) into result;
        ok_idx = ok_idx || check_ids[i];
        ok_vis = ok_vis || result::text;
    end loop;
  exception when others then
    -- Rerun each check on its own so one that fails, fails closed for its own claims only.
    -- Variables aren't rolled back, so they are reset.
    ok_idx = '{}';
    ok_vis = '{}';
    cur_role = null;
    cur_sub = null;

    for i in 1 .. total loop
      begin
        chk_role = roles[i];
        chk_claims = claims[i];

        if cur_role is distinct from chk_role then
          perform set_config('role', chk_role, true);
          cur_role = chk_role;
          if claim_settings then
            perform set_config('request.jwt.claim.role', cur_role, true);
          end if;
        end if;

        if claim_settings then
          chk_sub = coalesce(subs[i], '');

          if cur_sub is distinct from chk_sub then
            perform set_config('request.jwt.claim.sub', chk_sub, true);
            cur_sub = chk_sub;
          end if;
        end if;

        perform set_config('request.jwt.claims', chk_claims, true);
        execute format('execute %I(%L)', stmt_name, row_sets[set_ids[i] + 1]) into result;
        ok_idx = ok_idx || check_ids[i];
        ok_vis = ok_vis || result::text;
      exception when others then
        cur_role = null;
        cur_sub = null;
        raise warning 'realtime.check_rls_batch: check on % failed, its subscribers get nothing from this batch: %',
          entity, sqlerrm;
      end;
    end loop;
  end;

  perform set_config('role', null, true),
          set_config('request.jwt.claims', null, true);

  if claim_settings then
    perform set_config('request.jwt.claim.sub', '', true),
            set_config('request.jwt.claim.role', '', true);
  end if;

  return query select u.c, u.v::int[] from unnest(ok_idx, ok_vis) u(c, v);
end;
$function$;

alter function "realtime"."check_rls_batch"(regclass, text[], integer[], text[], text[], integer[], text[]) owner to "supabase_realtime_admin";

revoke all on function "realtime"."check_rls_batch"(regclass, text[], integer[], text[], text[], integer[], text[]) from public;
