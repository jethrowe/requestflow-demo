-- Keep quota/history rows after physical deletion, but permit removal of empty requests.
alter table requestflow_internal.test_documents drop constraint test_documents_state_check;
alter table requestflow_internal.test_documents add constraint test_documents_state_check
 check (state in ('reserved','uploaded','rejected','failed','deleting','deleted'));
alter table requestflow_internal.test_documents add column deleted_at timestamptz;
alter table requestflow_internal.test_documents alter column request_id drop not null;
alter table requestflow_internal.test_documents drop constraint test_documents_request_id_fkey;
alter table requestflow_internal.test_documents add constraint test_documents_request_id_fkey
 foreign key(request_id) references public.requests(id) on delete set null;
alter table requestflow_internal.test_documents add constraint test_documents_live_request
 check(request_id is not null or state='deleted');

create function requestflow_internal.prevent_request_delete_with_files()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if exists(select 1 from requestflow_internal.test_documents where request_id=old.id and state<>'deleted') then
  raise exception 'Delete stored test documents before deleting this request' using errcode='23503';
 end if;
 return old;
end $$;
revoke all on function requestflow_internal.prevent_request_delete_with_files() from public,anon,authenticated;
create trigger requests_preserve_stored_files before delete on public.requests
for each row execute function requestflow_internal.prevent_request_delete_with_files();

-- Only the authenticated-owner Edge Function can call these service RPCs.
-- A pending review must be approved or rejected before its document can be removed.
create function public.begin_test_document_delete(p_id uuid,p_owner_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare d requestflow_internal.test_documents; r public.requests;
begin
 if p_owner_id is null or not exists(select 1 from auth.users where id=p_owner_id and email_confirmed_at is not null and not coalesce(is_anonymous,false)) then return null; end if;
 select * into d from requestflow_internal.test_documents where id=p_id and owner_id=p_owner_id;
 if not found then return null; end if;
 if d.state='deleted' then return jsonb_build_object('deleted',true); end if;
 select * into r from public.requests where id=d.request_id and owner_id=p_owner_id for update;
 if not found then return null; end if;
 select * into d from requestflow_internal.test_documents where id=p_id and owner_id=p_owner_id for update;
 if not found then return null; end if;
 if d.state='deleted' then return jsonb_build_object('deleted',true); end if;
 if not (d.state in ('rejected','deleting') or (d.state='uploaded' and r.status='completed')
 or (d.state in ('failed','reserved') and d.created_at<now()-interval '10 minutes')) then return null; end if;
 -- Disable owner reads until deletion is confirmed. Retries can resume safely.
 update requestflow_internal.test_documents set state='deleting' where id=d.id;
 return jsonb_build_object('path',d.object_path);
end $$;
revoke all on function public.begin_test_document_delete(uuid,uuid) from public,anon,authenticated;
grant execute on function public.begin_test_document_delete(uuid,uuid) to service_role;

create function public.finish_test_document_delete(p_id uuid,p_owner_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare d requestflow_internal.test_documents;
begin
 select * into d from requestflow_internal.test_documents where id=p_id and owner_id=p_owner_id for update;
 if not found then return false; end if;
 if d.state='deleted' then return true; end if;
 if d.state<>'deleting' or exists(select 1 from storage.objects where bucket_id='request-documents' and name=d.object_path) then return false; end if;
 update requestflow_internal.test_documents set state='deleted',deleted_at=now() where id=d.id;
 return true;
end $$;
revoke all on function public.finish_test_document_delete(uuid,uuid) from public,anon,authenticated;
grant execute on function public.finish_test_document_delete(uuid,uuid) to service_role;

create or replace function public.get_test_documents(p_request_id uuid)
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',d.id,
 'path',case when d.state in ('uploaded','rejected') then d.object_path else null end,
 'mime_type',d.mime_type,'size_bytes',d.size_bytes,'state',d.state,'uploaded_at',d.uploaded_at,
 'rejection_note',d.rejection_note,'deleted_at',d.deleted_at,
 'delete_allowed',d.state in ('rejected','deleting') or (d.state='uploaded' and r.status='completed')
  or (d.state in ('reserved','failed') and d.created_at<now()-interval '10 minutes'))
 order by d.created_at desc),'[]'::jsonb)
 from requestflow_internal.test_documents d join public.requests r on r.id=d.request_id
 where r.id=p_request_id and r.owner_id=auth.uid() and d.owner_id=auth.uid()
$$;
