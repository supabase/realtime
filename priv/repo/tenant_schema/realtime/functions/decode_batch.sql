create or replace function realtime.decode_batch (
  changes     jsonb,
  filter_sets jsonb
)
  returns table (
    change_idx      integer,
    names           text[],
    "values"        text[],
    old_names       text[],
    old_values      text[],
    keys            jsonb,
    filter_set_idxs integer[]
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

alter function "realtime"."decode_batch"(jsonb, jsonb) owner to "supabase_realtime_admin";

revoke all on function "realtime"."decode_batch"(jsonb, jsonb) from public;
