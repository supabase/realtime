create or replace function realtime.equal_values (
  type_  regtype,
  lefts  text[],
  rights text[]
)
  returns table (
    l text,
    r text
  )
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

alter function "realtime"."equal_values"(regtype, text[], text[]) owner to "supabase_realtime_admin";

revoke all on function "realtime"."equal_values"(regtype, text[], text[]) from public;
