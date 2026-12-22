create or replace function realtime.cast_value (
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

alter function "realtime"."cast_value"(text, regtype) owner to "supabase_realtime_admin";

revoke all on function "realtime"."cast_value"(text, regtype) from public;
