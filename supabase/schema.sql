-- FamilyLink database schema. Run in Supabase SQL Editor.
create extension if not exists pgcrypto;
create table if not exists public.profiles (
 id uuid primary key references auth.users(id) on delete cascade,
 email text,
 created_at timestamptz not null default now()
);
create table if not exists public.groups (
 id uuid primary key default gen_random_uuid(),
 name text not null check(length(name) between 1 and 80),
 created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now()
);
create table if not exists public.group_members (
 group_id uuid not null references public.groups(id) on delete cascade,
 user_id uuid not null references public.profiles(id) on delete cascade,
 role text not null default 'member' check(role in ('admin','member')),
 joined_at timestamptz not null default now(),
 primary key(group_id,user_id)
);
create table if not exists public.messages (
 id uuid primary key default gen_random_uuid(),
 group_id uuid not null references public.groups(id) on delete cascade,
 user_id uuid not null references public.profiles(id) on delete cascade,
 body text not null check(length(body) between 1 and 4000),
 created_at timestamptz not null default now()
);
create table if not exists public.tasks (
 id uuid primary key default gen_random_uuid(),
 group_id uuid not null references public.groups(id) on delete cascade,
 title text not null check(length(title) between 1 and 300),
 assignee_email text,
 done boolean not null default false,
 created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now()
);
create table if not exists public.group_invites (
 id uuid primary key default gen_random_uuid(),
 group_id uuid not null references public.groups(id) on delete cascade,
 code text unique not null,
 created_by uuid not null references public.profiles(id),
 expires_at timestamptz not null default now()+interval '7 days',
 uses_left int not null default 10 check(uses_left>=0),
 invited_role text not null default 'member' check(invited_role in ('admin','member'))
);
alter table public.group_invites add column if not exists invited_role text not null default 'member' check(invited_role in ('admin','member'));
create or replace function public.is_group_member(gid uuid) returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.group_members where group_id=gid and user_id=auth.uid());
$$;
create or replace function public.is_group_admin(gid uuid) returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.group_members where group_id=gid and user_id=auth.uid() and role='admin');
$$;
create or replace function public.create_family_group(group_name text) returns uuid language plpgsql security definer set search_path=public as $$
 declare gid uuid;
 begin
 if auth.uid() is null then raise exception 'Нужна авторизация'; end if;
 insert into public.groups(name,created_by) values (group_name,auth.uid()) returning id into gid;
 insert into public.group_members(group_id,user_id,role) values(gid,auth.uid(),'admin');
 return gid;
 end $$;
drop function if exists public.create_group_invite(uuid);
create or replace function public.create_group_invite(target_group uuid, invite_role text) returns text language plpgsql security definer set search_path=public as $
 declare c text;
 begin
 if not public.is_group_admin(target_group) then raise exception 'Только администратор может создавать приглашения'; end if;
 if invite_role not in ('admin','member') then raise exception 'Недопустимая роль приглашения'; end if;
 c:=upper(substr(encode(gen_random_bytes(8),'hex'),1,10));
 insert into public.group_invites(group_id,code,created_by,invited_role) values(target_group,c,auth.uid(),invite_role);
 return c;
 end $;
create or replace function public.join_family_group(invite_code text) returns uuid language plpgsql security definer set search_path=public as $$
 declare inv public.group_invites%rowtype;
 begin
 if auth.uid() is null then raise exception 'Нужна авторизация'; end if;
 select * into inv from public.group_invites where code=upper(invite_code) and expires_at>now() and uses_left>0 for update;
 if not found then raise exception 'Код недействителен или истёк'; end if;
 insert into public.group_members(group_id,user_id,role) values(inv.group_id,auth.uid(),inv.invited_role) on conflict do nothing;
 if found then
   update public.group_invites set uses_left=uses_left-1 where id=inv.id;
 end if;
 return inv.group_id;
 end $$;
create or replace function public.leave_family_group(target_group uuid) returns boolean language plpgsql security definer set search_path=public as $
 declare my_role text; admin_count int;
 begin
 if auth.uid() is null then raise exception 'Нужна авторизация'; end if;
 select role into my_role from public.group_members where group_id=target_group and user_id=auth.uid();
 if my_role is null then raise exception 'Ты не состоишь в этой группе'; end if;
 if my_role='admin' then
   select count(*) into admin_count from public.group_members where group_id=target_group and role='admin' and user_id<>auth.uid();
   if admin_count=0 then raise exception 'Нельзя покинуть группу: сначала назначь другого администратора'; end if;
 end if;
 delete from public.group_members where group_id=target_group and user_id=auth.uid();
 return true;
 end $;
create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
 begin insert into public.profiles(id,email) values(new.id,new.email) on conflict(id) do update set email=excluded.email; return new; end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert or update of email on auth.users for each row execute procedure public.handle_new_user();
alter table public.profiles enable row level security;
alter table public.groups enable row level security;
alter table public.group_members enable row level security;
alter table public.messages enable row level security;
alter table public.tasks enable row level security;
alter table public.group_invites enable row level security;
drop policy if exists "read own profile and group profiles" on public.profiles;
create policy "read own profile and group profiles" on public.profiles for select using (id=auth.uid() or exists(select 1 from public.group_members a join public.group_members b on a.group_id=b.group_id where a.user_id=auth.uid() and b.user_id=profiles.id));
drop policy if exists "update own profile" on public.profiles;
create policy "update own profile" on public.profiles for update using(id=auth.uid()) with check(id=auth.uid());
drop policy if exists "members read groups" on public.groups;
create policy "members read groups" on public.groups for select using(public.is_group_member(id));
drop policy if exists "members read membership" on public.group_members;
create policy "members read membership" on public.group_members for select using(public.is_group_member(group_id));
drop policy if exists "members read messages" on public.messages;
create policy "members read messages" on public.messages for select using(public.is_group_member(group_id));
drop policy if exists "members send messages" on public.messages;
create policy "members send messages" on public.messages for insert with check(user_id=auth.uid() and public.is_group_member(group_id));
drop policy if exists "members read tasks" on public.tasks;
create policy "members read tasks" on public.tasks for select using(public.is_group_member(group_id));
drop policy if exists "admins create tasks" on public.tasks;
create policy "admins create tasks" on public.tasks for insert with check(created_by=auth.uid() and public.is_group_admin(group_id));
drop policy if exists "members update task status" on public.tasks;
create policy "members update task status" on public.tasks for update using(public.is_group_member(group_id)) with check(public.is_group_member(group_id));
drop policy if exists "admins read invites" on public.group_invites;
create policy "admins read invites" on public.group_invites for select using(public.is_group_admin(group_id));
revoke all on function public.is_group_member(uuid) from public;
revoke all on function public.is_group_admin(uuid) from public;
revoke all on function public.create_family_group(text) from public;
revoke all on function public.create_group_invite(uuid,text) from public;
revoke all on function public.leave_family_group(uuid) from public;
revoke all on function public.join_family_group(text) from public;
grant execute on function public.is_group_member(uuid),public.is_group_admin(uuid) to authenticated;
grant usage on schema public to authenticated;
grant select,update on public.profiles to authenticated;
grant select on public.groups,public.group_members to authenticated;
grant select,insert on public.messages to authenticated;
grant select,insert on public.tasks to authenticated;
grant update(done) on public.tasks to authenticated;
grant select on public.group_invites to authenticated;
grant execute on function public.create_family_group(text),public.create_group_invite(uuid,text),public.join_family_group(text),public.leave_family_group(uuid) to authenticated;
