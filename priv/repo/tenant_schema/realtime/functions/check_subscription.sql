create or replace function realtime.check_subscription (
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

alter function "realtime"."check_subscription"(regclass, jsonb, realtime.user_defined_filter[], text[]) owner to "supabase_realtime_admin";

revoke all on function "realtime"."check_subscription"(regclass, jsonb, realtime.user_defined_filter[], text[]) from public;
