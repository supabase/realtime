/*
Filters on char(n) and bit(n) columns compare the whole value.

Adds to issue_789_char_and_bit_length: filters on bit(n), values shorter than n, like, and
ordering.
*/

select 1 from pg_create_logical_replication_slot('realtime', 'wal2json', false);

create table public.codes(
    id int primary key,
    code char(5),
    short_code char(5),
    flags bit(3),
    flag_sets bit(3)[]
);

grant select on public.codes to authenticated;

prepare subscribe(int, realtime.user_defined_filter[]) as
    insert into realtime.subscription(subscription_id, entity, claims, filters)
    select seed_uuid($1), 'public.codes', jsonb_build_object('role', 'authenticated'), $2;

execute subscribe(1, '{}');

-- matches: the values differ after the first character
execute subscribe(2, array[('code', 'neq', 'hxxxx', false)::realtime.user_defined_filter]);
execute subscribe(3, array[('code', 'like', 'h%', false)::realtime.user_defined_filter]);
execute subscribe(4, array[('code', 'like', '%llo', false)::realtime.user_defined_filter]);
-- does not match: only the first character is the same
execute subscribe(5, array[('code', 'like', 'hxyz', false)::realtime.user_defined_filter]);

-- matches: char(n) pads with spaces, and a comparison ignores them
execute subscribe(6, array[('short_code', 'eq', 'ab', false)::realtime.user_defined_filter]);
-- does not match
execute subscribe(7, array[('short_code', 'neq', 'ab', false)::realtime.user_defined_filter]);
-- does not match: like sees the padding, as it does in a query on the table
execute subscribe(8, array[('short_code', 'like', 'ab', false)::realtime.user_defined_filter]);
execute subscribe(9, array[('short_code', 'like', 'ab%', false)::realtime.user_defined_filter]);

execute subscribe(10, array[('flags', 'eq', '101', false)::realtime.user_defined_filter]);
-- does not match: only the first bit is the same
execute subscribe(11, array[('flags', 'eq', '110', false)::realtime.user_defined_filter]);
-- matches: 101 sorts before 110
execute subscribe(12, array[('flags', 'lt', '110', false)::realtime.user_defined_filter]);
execute subscribe(13, array[('flags', 'in', '{101,111}', false)::realtime.user_defined_filter]);

select clear_wal();
insert into public.codes values (1, 'hello', 'ab', '101', '{101,010}');

select
    jsonb_pretty(rec::jsonb -> 'record') as record,
    (select array_agg(s.n order by s.n) from generate_series(1, 13) s(n) where seed_uuid(s.n) = any(subscription_ids)) as subscribers,
    errors
from
    walrus;

deallocate subscribe;
drop table public.codes;
select pg_drop_replication_slot('realtime');
truncate table realtime.subscription;
