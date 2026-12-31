/*
Tests that a change whose "pk" wal2json sent empty still goes through RLS when the table has a
primary key. wal2json does this when the table's relcache entry is invalidated (ANALYZE,
autovacuum) while it decodes the change. apply_rls used to send such a change to every
subscription as "Error 400: Bad Request, no primary key", whatever RLS said.

See supabase/realtime#2767. The race is not reproducible in a regression test, so the "pk" is
emptied here before the change reaches apply_rls.
*/

select 1 from pg_create_logical_replication_slot('realtime', 'wal2json', false);

create table public.notes(
    id int primary key,
    user_id uuid
);

create policy rls_note_select
on public.notes
to authenticated
using (user_id = auth.uid());

alter table public.notes enable row level security;

create table public.no_pk_notes(
    id int
);

insert into realtime.subscription(subscription_id, entity, claims)
select
    seed_uuid(a.ix),
    'public.notes',
    jsonb_build_object(
        'role', 'authenticated',
        'email', 'example@example.com',
        'sub', seed_uuid(a.ix)::text
    )
from
    generate_series(1, 2) a(ix);

insert into realtime.subscription(subscription_id, entity, claims)
select
    seed_uuid(3),
    'public.no_pk_notes',
    jsonb_build_object(
        'role', 'authenticated',
        'email', 'example@example.com',
        'sub', seed_uuid(3)::text
    );

create view walrus_empty_pk as
    select
        xyz.wal ->> 'type' as type,
        xyz.wal ->> 'table' as "table",
        xyz.wal -> 'record' as record,
        xyz.wal -> 'old_record' as old_record,
        xyz.is_rls_enabled,
        xyz.subscription_ids,
        xyz.errors
    from
        pg_logical_slot_get_changes(
            'realtime', null, null,
            'include-pk', '1',
            'include-transaction', 'false',
            'include-timestamp', 'true',
            'include-type-oids', 'true',
            'format-version', '2',
            'actions', 'insert,update,delete'
        ) x,
        lateral (
            select
                *
            from
                realtime.apply_rls(
                    wal := jsonb_set(norm(x.data::jsonb), '{pk}', '[]'),
                    max_record_bytes := 1048576
                )
        ) xyz(wal, is_rls_enabled, subscription_ids, errors);

select clear_wal();
insert into public.notes(id, user_id) values (1, seed_uuid(1));
update public.notes set user_id = seed_uuid(1) where id = 1;

-- Only seed_uuid(1) sees the insert and the update, with no error.
select
    type,
    "table",
    record,
    old_record,
    is_rls_enabled,
    subscription_ids,
    errors
from
   walrus_empty_pk;

delete from public.notes where id = 1;
insert into public.no_pk_notes(id) values (1);

-- The delete keeps the primary key in old_record. no_pk_notes has no primary key, so it still
-- gets the 400 error.
select
    type,
    "table",
    record,
    old_record,
    is_rls_enabled,
    subscription_ids,
    errors
from
   walrus_empty_pk;

drop view walrus_empty_pk;
drop table public.notes;
drop table public.no_pk_notes;
select pg_drop_replication_slot('realtime');
truncate table realtime.subscription;
