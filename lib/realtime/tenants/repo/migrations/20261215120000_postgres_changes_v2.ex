defmodule Realtime.Tenants.Migrations.PostgresChangesV2 do
  @moduledoc false

  use Ecto.Migration

  def change do
    # Only Postgres Changes v2 uses these; the wal2json functions stay for every other tenant.
    # Every column of every change is cast, so common types skip planning a dynamic statement.
    execute(~S"""
    create function realtime.cast_value (
      val   text,
      type_ regtype
    )
      returns jsonb
      language plpgsql
      stable
      AS $function$
    declare
      res jsonb;
    begin
      case type_
        when 'bytea'::regtype, 'text'::regtype, 'character varying'::regtype then return to_jsonb(val);
        when 'uuid'::regtype then return to_jsonb(val::uuid);
        when 'smallint'::regtype then return to_jsonb(val::smallint);
        when 'integer'::regtype then return to_jsonb(val::integer);
        when 'bigint'::regtype then return to_jsonb(val::bigint);
        when 'numeric'::regtype then return to_jsonb(val::numeric);
        when 'real'::regtype then return to_jsonb(val::real);
        when 'double precision'::regtype then return to_jsonb(val::double precision);
        when 'boolean'::regtype then return to_jsonb(val::boolean);
        when 'json'::regtype then
          -- json holds text jsonb can't, such as \u0000, which is delivered as a string.
          begin
            return to_jsonb(val::json);
          exception when others then
            return to_jsonb(val);
          end;
        when 'jsonb'::regtype then return val::jsonb;
        when 'timestamp with time zone'::regtype then return to_jsonb(val::timestamp with time zone);
        when 'timestamp without time zone'::regtype then return to_jsonb(val::timestamp without time zone);
        when 'date'::regtype then return to_jsonb(val::date);
        else
          execute format('select to_jsonb(%L::'|| pg_catalog.format_type(type_, -1) || ')', val) into res;
          return res;
      end case;
    end
    $function$;
    """)

    # realtime.subscription_check_filters as a read-only call, for subscriptions held in Realtime.
    execute(~S"""
    create function realtime.check_subscription (
      entity           regclass,
      claims           jsonb,
      filters          realtime.user_defined_filter[],
      selected_columns text[]
    )
      returns jsonb
      language plpgsql
      AS $function$
    declare
      claims_role regrole = realtime.to_regrole(claims ->> 'role');
      col_names text[] = coalesce(array_agg(a.attname order by a.attnum), '{}'::text[])
        from pg_catalog.pg_attribute a
        where a.attrelid = entity
          and a.attnum > 0
          and not a.attisdropped
          and pg_catalog.has_column_privilege(claims_role, a.attrelid, a.attnum, 'SELECT');
      filter realtime.user_defined_filter;
      col_type regtype;
      in_val jsonb;
      selected_col text;
    begin
      if claims_role is null then
        raise exception 'claims must carry a role';
      end if;

      for filter in select * from unnest(filters) loop
        if not filter.column_name = any(col_names) then
          raise exception 'invalid column for filter %', filter.column_name;
        end if;

        col_type = (
          select atttypid::regtype
          from pg_catalog.pg_attribute
          where attrelid = entity and attname = filter.column_name
        );

        if filter.op = 'in'::realtime.equality_op then
          in_val = realtime.cast_value(filter.value, (col_type::text || '[]')::regtype);
          if coalesce(jsonb_array_length(in_val), 0) > 100 then
            raise exception 'too many values for `in` filter. Maximum 100';
          end if;
        elsif filter.op = 'is'::realtime.equality_op then
          if filter.value not in ('null', 'true', 'false', 'unknown') then
            raise exception 'invalid value for is filter: must be null, true, false, or unknown';
          end if;
          if filter.value <> 'null' and col_type <> 'boolean'::regtype then
            raise exception 'is % filter requires a boolean column, got %', filter.value, col_type::text;
          end if;
        elsif filter.op in ('like'::realtime.equality_op, 'ilike'::realtime.equality_op) then
          if not exists (
            select 1 from pg_catalog.pg_operator where oprname = '~~' and oprleft = col_type
          ) then
            raise exception 'operator % requires a text-compatible column type, got %', filter.op::text, col_type::text;
          end if;
          -- A trailing unpaired escape would raise inside decode_batch on every match.
          if filter.value ~ '(^|[^\\])(\\\\)*\\$' then
            raise exception 'invalid pattern for % filter: must not end with escape character', filter.op::text;
          end if;
        elsif filter.op in ('match'::realtime.equality_op, 'imatch'::realtime.equality_op) then
          if not exists (
            select 1 from pg_catalog.pg_operator
            where oprname = case when filter.op = 'imatch'::realtime.equality_op then '~*' else '~' end
              and oprleft = col_type
              and oprright = col_type
              and oprresult = 'boolean'::regtype
          ) then
            raise exception 'operator % requires a text-compatible column type, got %', filter.op::text, col_type::text;
          end if;
          begin
            perform '' ~ filter.value;
          exception when others then
            raise exception 'invalid regular expression for % filter: %', filter.op::text, sqlerrm;
          end;
        else
          perform realtime.cast_value(filter.value, col_type);
        end if;

        -- Some types (json, xml, point) lack the operator and would raise on every batch, so the
        -- comparison is resolved on NULL here to fail the join instead.
        if filter.op in ('eq'::realtime.equality_op, 'neq'::realtime.equality_op, 'lt'::realtime.equality_op,
                         'lte'::realtime.equality_op, 'gt'::realtime.equality_op, 'gte'::realtime.equality_op,
                         'in'::realtime.equality_op, 'isdistinct'::realtime.equality_op) then
          begin
            perform realtime.check_equality_op(filter.op, col_type, null, filter.value, false);
          exception when undefined_function then
            raise exception 'operator % is not supported for column type %', filter.op::text, col_type::text;
          end;
        end if;
      end loop;

      selected_col = (select c from unnest(selected_columns) c where c <> all(col_names) limit 1);
      if selected_col is not null then
        raise exception 'invalid column for select %', selected_col;
      end if;

      return jsonb_build_object(
        'filters', coalesce(
          (select jsonb_agg(
                    jsonb_build_object('column_name', f.column_name, 'op', f.op, 'value', f.value, 'negate', coalesce(f.negate, false))
                    order by f.column_name, f.op, f.value, f.negate)
           from unnest(filters) f),
          '[]'::jsonb),
        'selected_columns', case
          when selected_columns is null then null
          else coalesce((select jsonb_agg(c order by c) from unnest(selected_columns) c), '[]'::jsonb)
        end
      );
    end;
    $function$;
    """)

    # One hashable join instead of one statement per (value, eq filter) pair.
    execute(~S"""
    create function realtime.equal_values (
      type_  regtype,
      lefts  text[],
      rights text[]
    )
      returns table (l text, r text)
      language plpgsql
      stable
      AS $function$
    begin
      return query execute format(
        'select a, b from unnest($1) a join unnest($2) b on a::%1$s = b::%1$s',
        pg_catalog.format_type(type_, -1)
      ) using lefts, rights;
    end;
    $function$;
    """)

    # Filters run on the values the change carried, not the row as it is now, with apply_rls's
    # operators. RLS checks are left to check_rls_batch.
    execute(~S"""
    create function realtime.decode_batch (
      changes     jsonb,
      filter_sets jsonb
    )
      returns table (
        change_idx      int,
        names           text[],
        "values"        text[],
        old_names       text[],
        old_values      text[],
        keys            jsonb,
        filter_set_idxs int[]
      )
      language plpgsql
      AS $function$
    begin
      return query
        with ch as (
          select (t.ord - 1)::int as idx, t.c, (t.c ->> 'relid')::oid as relid, t.c ->> 'action' as action
          from jsonb_array_elements(changes) with ordinality t(c, ord)
        ),
        filters as materialized (
          select (s.ord - 1)::int as set_idx, (s.fset ->> 'relid')::oid as relid,
                 jsonb_array_length(s.fset -> 'filters') as filter_count,
                 f.x ->> 'column_name' as name, (f.x ->> 'op')::realtime.equality_op as op, f.x ->> 'value' as value,
                 coalesce((f.x ->> 'negate')::boolean, false) as negate
          from jsonb_array_elements(filter_sets) with ordinality s(fset, ord),
               jsonb_array_elements(s.fset -> 'filters') f(x)
        ),
        filtered as materialized (
          select ch.idx, ch.relid, x ->> 'name' as name, (x ->> 'typeoid')::oid as typeoid, x ->> 'value' as value
          from ch, jsonb_array_elements(case when ch.action = 'D' then ch.c -> 'identity' else ch.c -> 'columns' end) x
          where (ch.relid, x ->> 'name') in (select f.relid, f.name from filters f)
        ),
        equal as materialized (
          select c.relid, c.name, c.typeoid, e.l, e.r
          from (select relid, name, typeoid, array_agg(distinct value) as lefts from filtered group by relid, name, typeoid) c
          join (
            select f.relid, f.name, array_agg(distinct f.value) as rights
            from filters f
            where f.op = 'eq' and not f.negate
            group by f.relid, f.name
          ) r on r.relid = c.relid and r.name = c.name
          cross join lateral realtime.equal_values(c.typeoid::regtype, c.lefts, r.rights) e
        ),
        equal_hits as materialized (
          select c.idx, c.relid, c.name, e.r
          from filtered c
          join equal e on e.relid = c.relid and e.name = c.name and e.typeoid = c.typeoid and e.l = c.value
        ),
        passed as (
          select h.idx, f.set_idx, f.filter_count
          from equal_hits h
          join filters f on f.relid = h.relid and f.name = h.name and f.value = h.r and f.op = 'eq' and not f.negate
          union all
          select c.idx, f.set_idx, f.filter_count
          from filtered c
          join filters f on f.relid = c.relid and f.name = c.name and (f.op is distinct from 'eq' or f.negate)
          where realtime.check_equality_op(f.op, c.typeoid::regtype, c.value, f.value, f.negate)
        ),
        passing as (
          select s.idx, array_agg(s.set_idx order by s.set_idx) as fidx
          from (select idx, set_idx from passed group by idx, set_idx, filter_count having count(*) = filter_count) s
          group by s.idx
        ),
        pk as materialized (
          select i.indrelid as relid, array_agg(a.attname::text) as names
          from pg_catalog.pg_index i
          join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
          where i.indisprimary and i.indrelid in (select ch.relid from ch)
          group by i.indrelid
        )
        select ch.idx,
               coalesce(nc.names, '{}'),
               coalesce(nc.vals, '{}'),
               coalesce(oc.names, '{}'),
               coalesce(oc.vals, '{}'),
               (select jsonb_object_agg(x ->> 'name', x -> 'value')
                from jsonb_array_elements(case when ch.action = 'D' then ch.c -> 'identity' else ch.c -> 'columns' end) x
                where (x ->> 'name') = any(pk.names)),
               coalesce(p.fidx, '{}')
        from ch
        left join lateral (
          select array_agg(x ->> 'name' order by n) as names,
                 array_agg(realtime.cast_value(x ->> 'value', (x ->> 'typeoid')::regtype)::text order by n) as vals
          from jsonb_array_elements(ch.c -> 'columns') with ordinality v(x, n)
        ) nc on true
        left join lateral (
          select array_agg(x ->> 'name' order by n) as names,
                 array_agg(realtime.cast_value(x ->> 'value', (x ->> 'typeoid')::regtype)::text order by n) as vals
          from jsonb_array_elements(ch.c -> 'identity') with ordinality v(x, n)
        ) oc on true
        left join pk on pk.relid = ch.relid
        left join passing p on p.idx = ch.idx
        order by ch.idx;
    -- Reported as a row, so changes that can't be read are told apart from a query that failed.
    exception when others then
      return query select -1, array[sqlerrm], null::text[], null::text[], null::text[], null::jsonb, null::int[];
    end;
    $function$;
    """)

    # Many RLS checks on one relation in one call, through one prepared statement per connection.
    # jit is off: an expensive policy's plan passes jit_above_cost and would be compiled on every check.
    # A check without a sub must not see the previous check's.
    check = ~S"""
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
    """

    ~S"""
    create function realtime.check_rls_batch (
      entity    regclass,
      row_sets  text[],
      check_ids int[],
      roles     text[],
      claims    text[],
      set_ids   int[],
      subs      text[]
    )
      returns table (
        check_idx int,
        visible   int[]
      )
      language plpgsql
      set jit = off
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
    {{check}}    end loop;
      exception when others then
        -- Rerun each check on its own so one that fails, fails closed for its own claims only.
        -- Variables aren't rolled back, so they are reset.
        ok_idx = '{}';
        ok_vis = '{}';
        cur_role = null;
        cur_sub = null;

        for i in 1 .. total loop
          begin
    {{check}}      exception when others then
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
    """
    |> String.replace("{{check}}", check)
    |> execute()

    signatures = [
      "cast_value(text, regtype)",
      "check_subscription(regclass, jsonb, realtime.user_defined_filter[], text[])",
      "equal_values(regtype, text[], text[])",
      "decode_batch(jsonb, jsonb)",
      "check_rls_batch(regclass, text[], int[], text[], text[], int[], text[])"
    ]

    for signature <- signatures do
      execute("alter function realtime.#{signature} owner to supabase_realtime_admin")
    end

    # These take claims as an argument, so any caller could ask what another user may see.
    for signature <- signatures do
      execute("revoke execute on function realtime.#{signature} from public, anon, authenticated, service_role")
    end
  end
end
