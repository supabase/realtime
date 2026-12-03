/*
    Tests that list_changes delivers changes to a partitioned table.

    wal2json reports them under the leaf partition holding the row. With publish_via_partition_root
    they must come out as the partitioned table, which is the only one the publication lists.
    Without it the publication lists the leaves, which are reported as themselves.
*/
select 1 from pg_create_logical_replication_slot('realtime', 'wal2json', false);

create table public.measurements(
    id int,
    taken_on date,
    user_id uuid,
    primary key (id, taken_on)
) partition by range (taken_on);

create table public.measurements_2026
partition of public.measurements
for values from ('2026-01-01') to ('2027-01-01');

create policy rls_measurement_select
on public.measurements
to authenticated
using (user_id = auth.uid());

alter table public.measurements enable row level security;

create publication
    partitioned_pub
for table
    public.measurements
with (
    publish = 'insert,update,delete',
    publish_via_partition_root = true
);

select pubname, schemaname, tablename from pg_publication_tables where pubname = 'partitioned_pub';

insert into realtime.subscription(subscription_id, entity, claims)
select
    seed_uuid(1),
    'public.measurements',
    jsonb_build_object(
        'role', 'authenticated',
        'email', 'example@example.com',
        'sub', seed_uuid(1)::text  -- should see result according to RLS
    );

insert into realtime.subscription(subscription_id, entity, claims)
select
    seed_uuid(2),
    'public.measurements',
    jsonb_build_object(
        'role', 'authenticated',
        'email', 'example@example.com',
        'sub', seed_uuid(2)::text  -- should NOT see result
    );

select clear_wal();
insert into public.measurements(id, taken_on, user_id) values (1, '2026-05-01', seed_uuid(1));

-- Expect the change as public.measurements, for seed_uuid(1) only
select
    jsonb_pretty(wal - 'commit_timestamp'),
    is_rls_enabled,
    subscription_ids,
    errors
from
    realtime.list_changes('partitioned_pub', 'realtime', 100, 1048576);


select clear_wal();
insert into public.measurements(id, taken_on, user_id) values (3, '2026-07-01', seed_uuid(1));

-- Same through list_changes_sync
select
    wal ->> 'schema' as schema,
    wal ->> 'table' as table,
    wal -> 'record' as record,
    subscription_ids
from
    realtime.list_changes_sync('partitioned_pub', 'realtime', 100, 1048576);


alter publication partitioned_pub set (publish_via_partition_root = false);

select pubname, schemaname, tablename from pg_publication_tables where pubname = 'partitioned_pub';

truncate table realtime.subscription;

insert into realtime.subscription(subscription_id, entity, claims)
select
    seed_uuid(1),
    'public.measurements_2026',
    jsonb_build_object(
        'role', 'authenticated',
        'email', 'example@example.com',
        'sub', seed_uuid(1)::text
    );

select clear_wal();
insert into public.measurements(id, taken_on, user_id) values (2, '2026-06-01', seed_uuid(1));

-- Expect the change as public.measurements_2026
select
    jsonb_pretty(wal - 'commit_timestamp'),
    is_rls_enabled,
    subscription_ids,
    errors
from
    realtime.list_changes('partitioned_pub', 'realtime', 100, 1048576);


drop publication partitioned_pub;
drop table public.measurements;
truncate table realtime.subscription;


-- Parent without a primary key, partitions with their own. The same id can be in both partitions,
-- so the partition's key can't be used to check RLS on the parent.
create table public.notes(
    id int,
    region text,
    user_id uuid
) partition by list (region);

create table public.notes_eu partition of public.notes for values in ('eu');
create table public.notes_us partition of public.notes for values in ('us');
alter table public.notes_eu add primary key (id);
alter table public.notes_us add primary key (id);

create policy rls_notes_select
on public.notes
to authenticated
using (user_id = auth.uid());

alter table public.notes enable row level security;

create publication notes_pub for table public.notes with (publish_via_partition_root = true);

insert into realtime.subscription(subscription_id, entity, claims)
select
    seed_uuid(1),
    'public.notes',
    jsonb_build_object(
        'role', 'authenticated',
        'email', 'example@example.com',
        'sub', seed_uuid(1)::text
    );

insert into public.notes(id, region, user_id) values (1, 'us', seed_uuid(1));

select clear_wal();
insert into public.notes(id, region, user_id) values (1, 'eu', seed_uuid(2));

-- Expect a no primary key error, not seed_uuid(2)'s row
select
    wal ->> 'table' as table,
    wal -> 'record' as record,
    subscription_ids,
    errors
from
    realtime.list_changes('notes_pub', 'realtime', 100, 1048576);


drop publication notes_pub;
drop table public.notes;
select pg_drop_replication_slot('realtime');
truncate table realtime.subscription;
