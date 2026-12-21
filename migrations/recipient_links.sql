create table requestflow_internal.recipient_links(
  request_id uuid primary key references public.requests(id) on delete cascade,
  token_hash bytea not null unique,
  expires_at timestamptz not null,
  issued_at timestamptz not null default now()
);
alter table requestflow_internal.recipient_links enable row level security;
revoke all on requestflow_internal.recipient_links from public, anon, authenticated;

create function public.issue_recipient_link(p_request_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare v_token text; v_expiry timestamptz; v_request public.requests;
begin
  select * into v_request from public.requests where id=p_request_id and owner_id=auth.uid() for update;
  if not found or v_request.status<>'pending' then raise exception 'Request unavailable' using errcode='P0001'; end if;
  v_token:=pg_catalog.encode(extensions.gen_random_bytes(32),'hex');
  v_expiry:=now()+interval '30 days';
  insert into requestflow_internal.recipient_links(request_id,token_hash,expires_at)
  values(p_request_id,extensions.digest(v_token,'sha256'),v_expiry)
  on conflict(request_id) do update set token_hash=excluded.token_hash,expires_at=excluded.expires_at,issued_at=now();
  return jsonb_build_object('token',v_token,'expires_at',v_expiry);
end $$;
revoke all on function public.issue_recipient_link(uuid) from public,anon,authenticated;
grant execute on function public.issue_recipient_link(uuid) to authenticated;

create function public.revoke_recipient_link(p_request_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  perform 1 from public.requests where id=p_request_id and owner_id=auth.uid() for update;
  if not found then raise exception 'Request unavailable' using errcode='P0001'; end if;
  delete from requestflow_internal.recipient_links where request_id=p_request_id;
  return true;
end $$;
revoke all on function public.revoke_recipient_link(uuid) from public,anon,authenticated;
grant execute on function public.revoke_recipient_link(uuid) to authenticated;

create function public.recipient_request(p_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object(
  'business_name',coalesce(b.business_name,'RequestFlow business'),
  'recipient_name',c.name,
  'title',r.title,'request_type',r.request_type,'due_date',r.due_date,
  'instructions',r.instructions,'status',r.status,'completion_requirement',r.completion_requirement)
 from requestflow_internal.recipient_links l
 join public.requests r on r.id=l.request_id
 join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 left join public.business_profiles b on b.owner_id=r.owner_id
 where p_token ~ '^[0-9a-f]{64}$' and l.token_hash=extensions.digest(p_token,'sha256')
   and l.expires_at>now()
$$;
revoke all on function public.recipient_request(text) from public,anon,authenticated;
grant execute on function public.recipient_request(text) to anon;

create function public.confirm_recipient_request(p_token text)
returns boolean language plpgsql security definer set search_path='' as $$
declare v_id uuid; v_req public.requests;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return false; end if;
  select request_id into v_id from requestflow_internal.recipient_links
    where token_hash=extensions.digest(p_token,'sha256') and expires_at>now();
  if not found then return false; end if;
  select * into v_req from public.requests where id=v_id for update;
  if not found or v_req.status<>'pending' or v_req.completion_requirement<>'recipient_submission_owner_approval' then return false; end if;
  perform 1 from requestflow_internal.recipient_links where request_id=v_id
     and token_hash=extensions.digest(p_token,'sha256') and expires_at>now() for update;
  if not found then return false; end if;
  update public.requests set status='submitted' where id=v_id;
  return true;
end $$;
revoke all on function public.confirm_recipient_request(text) from public,anon,authenticated;
grant execute on function public.confirm_recipient_request(text) to anon;

-- Revoke links on changes to the intended recipient, completion requirements,
-- or when a completed/submitted request is reopened.
create function requestflow_internal.invalidate_changed_request_link()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if old.contact_id is distinct from new.contact_id
    or old.completion_requirement is distinct from new.completion_requirement
    or (old.status<>'pending' and new.status='pending') then
    delete from requestflow_internal.recipient_links where request_id=new.id;
 end if;
 return new;
end $$;
revoke all on function requestflow_internal.invalidate_changed_request_link() from public,anon,authenticated;
create trigger requests_revoke_recipient_link after update on public.requests
for each row execute function requestflow_internal.invalidate_changed_request_link();

create function requestflow_internal.invalidate_changed_contact_links()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if old.email is distinct from new.email or old.name is distinct from new.name then
   delete from requestflow_internal.recipient_links l using public.requests r
   where l.request_id=r.id and r.contact_id=new.id and r.owner_id=new.owner_id;
 end if;
 return new;
end $$;
revoke all on function requestflow_internal.invalidate_changed_contact_links() from public,anon,authenticated;
create trigger contacts_revoke_recipient_links after update on public.contacts
for each row execute function requestflow_internal.invalidate_changed_contact_links();
