-- Restricted fictional-document preview. Storage objects are written only via the Storage API.
create table requestflow_internal.test_documents (
 id uuid primary key default gen_random_uuid(),
 request_id uuid not null references public.requests(id) on delete restrict,
 owner_id uuid not null,
 object_path text not null unique,
 mime_type text not null check(mime_type in ('application/pdf','image/jpeg','image/png')),
 size_bytes integer not null check(size_bytes between 1 and 5242880),
 request_version timestamptz not null,
 state text not null default 'reserved' check(state in ('reserved','uploaded','rejected','failed')),
 created_at timestamptz not null default now(),
 uploaded_at timestamptz,
 rejection_note text check(char_length(rejection_note)<=500)
);
alter table requestflow_internal.test_documents enable row level security;
revoke all on requestflow_internal.test_documents from public,anon,authenticated;

-- Both reservation and finalization check the current token, owner email and request.
create function public.reserve_test_document(p_token text,p_type text,p_size integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare v_id uuid; v_req public.requests; v_doc uuid; v_path text; v_ext text;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' or p_size is null or p_size not between 1 and 5242880 then return null; end if;
 v_ext:=case p_type when 'application/pdf' then 'pdf' when 'image/jpeg' then 'jpg' when 'image/png' then 'png' else null end;
 if v_ext is null then return null; end if;
 select request_id into v_id from requestflow_internal.recipient_links where token_hash=extensions.digest(p_token,'sha256') and expires_at>now();
 if not found then return null; end if;
 -- Serialize reservations project-wide to enforce preview limits even with concurrent uploads.
 perform pg_catalog.pg_advisory_xact_lock(271834022);
 select * into v_req from public.requests where id=v_id for update;
 if not found or v_req.status<>'pending' or v_req.request_type not in ('document_request','expiration_renewal') or v_req.completion_requirement<>'recipient_submission_owner_approval' then return null; end if;
 perform 1 from requestflow_internal.recipient_links where request_id=v_id and token_hash=extensions.digest(p_token,'sha256') and expires_at>now() for update;
 if not found then return null; end if;
 perform 1 from public.contacts c join auth.users u on u.id=v_req.owner_id and u.email_confirmed_at is not null
 where c.id=v_req.contact_id and c.owner_id=v_req.owner_id and lower(c.email)=lower(u.email);
 if not found then return null; end if;
 if (select count(*) from requestflow_internal.test_documents where request_id=v_id)>=3
 or (select count(*) from requestflow_internal.test_documents)>=30
 or (select count(*) from requestflow_internal.test_documents where created_at>now()-interval '24 hours')>=10
 or exists(select 1 from requestflow_internal.test_documents where request_id=v_id and state='reserved' and created_at>now()-interval '3 minutes') then return null; end if;
 v_doc:=gen_random_uuid();
 v_path:=v_req.owner_id::text||'/'||v_id::text||'/'||v_doc::text||'.'||v_ext;
 insert into requestflow_internal.test_documents(id,request_id,owner_id,object_path,mime_type,size_bytes,request_version)
 values(v_doc,v_id,v_req.owner_id,v_path,p_type,p_size,v_req.updated_at);
 return jsonb_build_object('id',v_doc,'path',v_path);
end $$;
revoke all on function public.reserve_test_document(text,text,integer) from public,anon,authenticated;
grant execute on function public.reserve_test_document(text,text,integer) to service_role;

create function public.finish_test_document(p_id uuid,p_token text)
returns boolean language plpgsql security definer set search_path='' as $$
declare v_doc requestflow_internal.test_documents; v_req public.requests;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return false; end if;
 select * into v_doc from requestflow_internal.test_documents where id=p_id;
 if not found then return false; end if;
 select * into v_req from public.requests where id=v_doc.request_id for update;
 if not found or v_req.status<>'pending' or v_req.owner_id<>v_doc.owner_id or v_req.updated_at<>v_doc.request_version or v_req.request_type not in ('document_request','expiration_renewal') or v_req.completion_requirement<>'recipient_submission_owner_approval' then return false; end if;
 select * into v_doc from requestflow_internal.test_documents where id=p_id and state='reserved' and created_at>now()-interval '3 minutes' for update;
 if not found then return false; end if;
 perform 1 from requestflow_internal.recipient_links where request_id=v_req.id and token_hash=extensions.digest(p_token,'sha256') and expires_at>now() for update;
 if not found then return false; end if;
 perform 1 from public.contacts c join auth.users u on u.id=v_req.owner_id and u.email_confirmed_at is not null where c.id=v_req.contact_id and c.owner_id=v_req.owner_id and lower(c.email)=lower(u.email);
 if not found then return false; end if;
 -- Read Storage metadata only; do not write Storage tables.
 if not exists(select 1 from storage.objects where bucket_id='request-documents' and name=v_doc.object_path) then return false; end if;
 update requestflow_internal.test_documents set state='uploaded',uploaded_at=now() where id=p_id;
 update public.requests set status='submitted' where id=v_req.id;
 return true;
end $$;
revoke all on function public.finish_test_document(uuid,text) from public,anon,authenticated;
grant execute on function public.finish_test_document(uuid,text) to service_role;

create function public.fail_test_document(p_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
begin
 update requestflow_internal.test_documents set state='failed' where id=p_id and state='reserved';
 return found;
end $$;
revoke all on function public.fail_test_document(uuid) from public,anon,authenticated;
grant execute on function public.fail_test_document(uuid) to service_role;

create function public.get_test_documents(p_request_id uuid)
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'path',d.object_path,'mime_type',d.mime_type,'size_bytes',d.size_bytes,'state',d.state,'uploaded_at',d.uploaded_at,'rejection_note',d.rejection_note) order by d.created_at desc),'[]'::jsonb)
 from requestflow_internal.test_documents d join public.requests r on r.id=d.request_id
 where r.id=p_request_id and r.owner_id=auth.uid() and d.owner_id=auth.uid() and d.state in ('uploaded','rejected')
$$;
revoke all on function public.get_test_documents(uuid) from public,anon,authenticated;
grant execute on function public.get_test_documents(uuid) to authenticated;

create function public.can_read_test_document(p_path text)
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from requestflow_internal.test_documents d join public.requests r on r.id=d.request_id
 where d.object_path=p_path and d.owner_id=auth.uid() and r.owner_id=auth.uid() and d.state in ('uploaded','rejected'))
$$;
revoke all on function public.can_read_test_document(text) from public,anon,authenticated;
grant execute on function public.can_read_test_document(text) to authenticated;
create policy duetandem_owner_document_read on storage.objects for select to authenticated
using (bucket_id='request-documents' and public.can_read_test_document(name));

create function public.reject_test_document(p_request_id uuid,p_reason text)
returns boolean language plpgsql security definer set search_path='' as $$
begin
 if p_reason is null or char_length(trim(p_reason)) not between 1 and 500 then return false; end if;
 perform 1 from public.requests where id=p_request_id and owner_id=auth.uid() and status='submitted' for update;
 if not found then return false; end if;
 update requestflow_internal.test_documents set state='rejected',rejection_note=trim(p_reason)
 where request_id=p_request_id and owner_id=auth.uid() and state='uploaded';
 if not found then return false; end if;
 update public.requests set status='pending' where id=p_request_id and owner_id=auth.uid();
 return true;
end $$;
revoke all on function public.reject_test_document(uuid,text) from public,anon,authenticated;
grant execute on function public.reject_test_document(uuid,text) to authenticated;

-- A reopened file is historical, not an active submission.
create function requestflow_internal.archive_reopened_test_documents()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if old.status<>'pending' and new.status='pending' then
 update requestflow_internal.test_documents set state='rejected',rejection_note=coalesce(rejection_note,'Request reopened by owner.')
 where request_id=new.id and state='uploaded';
 end if;
 return new;
end $$;
revoke all on function requestflow_internal.archive_reopened_test_documents() from public,anon,authenticated;
create trigger requests_archive_reopened_test_documents after update on public.requests
for each row execute function requestflow_internal.archive_reopened_test_documents();

create or replace function public.recipient_request(p_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object(
  'business_name',coalesce(b.business_name,'DueTandem business'),'recipient_name',c.name,
  'title',r.title,'request_type',r.request_type,'due_date',r.due_date,
  'instructions',r.instructions,'status',r.status,'completion_requirement',r.completion_requirement,
  'upload_allowed',r.status='pending' and r.request_type in ('document_request','expiration_renewal')
   and r.completion_requirement='recipient_submission_owner_approval'
   and exists(select 1 from auth.users u where u.id=r.owner_id and u.email_confirmed_at is not null and lower(u.email)=lower(c.email)),
  'rejection_note',case when r.status='pending' then (select d.rejection_note from requestflow_internal.test_documents d where d.request_id=r.id and d.state='rejected' order by d.created_at desc limit 1) else null end)
 from requestflow_internal.recipient_links l join public.requests r on r.id=l.request_id
 join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 left join public.business_profiles b on b.owner_id=r.owner_id
 where p_token ~ '^[0-9a-f]{64}$' and l.token_hash=extensions.digest(p_token,'sha256') and l.expires_at>now()
$$;

create or replace function public.confirm_recipient_request(p_token text)
returns boolean language plpgsql security definer set search_path='' as $$
declare v_id uuid; v_req public.requests;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return false; end if;
 select request_id into v_id from requestflow_internal.recipient_links where token_hash=extensions.digest(p_token,'sha256') and expires_at>now();
 if not found then return false; end if;
 select * into v_req from public.requests where id=v_id for update;
 if not found or v_req.status<>'pending' or v_req.request_type in ('document_request','expiration_renewal') or v_req.completion_requirement<>'recipient_submission_owner_approval' then return false; end if;
 perform 1 from requestflow_internal.recipient_links where request_id=v_id and token_hash=extensions.digest(p_token,'sha256') and expires_at>now() for update;
 if not found then return false; end if;
 update public.requests set status='submitted' where id=v_id;
 return true;
end $$;

grant execute on function public.recipient_request(text) to service_role;
