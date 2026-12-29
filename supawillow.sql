-- Supawillow: complete database. Run ONCE on a new, empty Supabase project.

-- ===== 001_core.sql =====
-- Supawillow core. All money is in pesewas (GHS 1 = 100). Run once on a NEW Supabase project.
create table organisations(id uuid primary key default gen_random_uuid(), name text not null, org_type text,
  status text not null default 'pending' check(status in('pending','approved','rejected','suspended')), created_at timestamptz not null default now());
create table profiles(id uuid primary key references auth.users on delete cascade, org_id uuid not null references organisations,
  full_name text, phone text);
create table admins(user_id uuid primary key references auth.users on delete cascade);
create table wallets(org_id uuid primary key references organisations,
  balance bigint not null default 0 check(balance>=0), reserved bigint not null default 0 check(reserved>=0));
create table wallet_ledger(id bigint generated always as identity primary key, org_id uuid not null references organisations,
  kind text not null check(kind in('topup','reserve','charge','release','refund','adjustment')), amount bigint not null,
  balance_before bigint not null, balance_after bigint not null, reserved_after bigint not null,
  reference text not null unique, created_at timestamptz not null default now());
create table reservations(ref text primary key, org_id uuid not null references organisations, open bigint not null check(open>=0));
create table sender_ids(id uuid primary key default gen_random_uuid(), org_id uuid not null references organisations,
  name text not null check(name ~ '^[A-Za-z0-9 ]{3,11}$'),
  status text not null default 'pending' check(status in('pending','processing','awaiting_payment','active','suspended','rejected')),
  admin_disabled boolean not null default false, paid_until timestamptz, unique(org_id,name));
create table payments(reference text primary key, org_id uuid not null references organisations,
  kind text not null check(kind in('topup','sender_registration','sender_renewal')), sender_id uuid references sender_ids,
  amount bigint not null check(amount>0), status text not null default 'pending' check(status in('pending','paid','failed','review')),
  created_at timestamptz not null default now(), paid_at timestamptz);
create table settings(key text primary key, value int not null);
insert into settings values('grace_days',3),('segment_price',4);
create table audit_logs(id bigint generated always as identity primary key, admin_id uuid, action text, target uuid, reason text,
  created_at timestamptz not null default now());

create function no_change() returns trigger language plpgsql as $$begin raise exception 'history cannot be changed'; end$$;
create trigger ledger_locked before update or delete on wallet_ledger for each row execute function no_change();
create trigger audit_locked before update or delete on audit_logs for each row execute function no_change();

create function my_org() returns uuid language sql stable security definer set search_path=public as
$$select org_id from profiles where id=auth.uid()$$;
create function is_admin() returns boolean language sql stable security definer set search_path=public as
$$select exists(select 1 from admins where user_id=auth.uid())$$;

create function on_signup() returns trigger language plpgsql security definer set search_path=public as $$
declare o uuid; m jsonb := coalesce(new.raw_user_meta_data,'{}');
begin
  insert into organisations(name,org_type) values(coalesce(m->>'organisation','Unnamed'),m->>'org_type') returning id into o;
  insert into profiles values(new.id,o,m->>'full_name',m->>'phone');
  insert into wallets(org_id) values(o);
  return new;
end$$;
create trigger signup after insert on auth.users for each row execute function on_signup();

-- The only way a balance changes. Row lock stops two requests spending the same money.
create function wallet_post(p_org uuid,p_kind text,p_bal bigint,p_res bigint,p_ref text) returns void
language plpgsql security definer set search_path=public as $$
declare w wallets;
begin
  select * into strict w from wallets where org_id=p_org for update;
  if w.balance+p_bal<0 then raise exception 'insufficient balance'; end if;
  update wallets set balance=balance+p_bal, reserved=reserved+p_res where org_id=p_org;
  insert into wallet_ledger(org_id,kind,amount,balance_before,balance_after,reserved_after,reference)
  values(p_org,p_kind,case when p_bal<>0 then p_bal else p_res end,w.balance,w.balance+p_bal,w.reserved+p_res,p_ref);
end$$;

create function reserve_credit(p_org uuid,p_ref text,p_segments int) returns void
language plpgsql security definer set search_path=public as $$
declare cost bigint;
begin
  if p_segments is null or p_segments<=0 then raise exception 'bad segment count'; end if;
  if not exists(select 1 from organisations where id=p_org and status='approved') then raise exception 'account not approved'; end if;
  select p_segments*value into cost from settings where key='segment_price';
  insert into reservations values(p_ref,p_org,cost);
  perform wallet_post(p_org,'reserve',-cost,cost,'reserve:'||p_ref);
end$$;

-- p_charge=true: SMS accepted. false: confirmed not sent, money returns. p_event must be unique per message.
create function settle_credit(p_ref text,p_event text,p_amount bigint,p_charge boolean) returns void
language plpgsql security definer set search_path=public as $$
declare r reservations;
begin
  select * into strict r from reservations where ref=p_ref for update;
  if exists(select 1 from wallet_ledger where reference=p_event) then return; end if;
  if p_amount<=0 or p_amount>r.open then raise exception 'amount exceeds reservation'; end if;
  update reservations set open=open-p_amount where ref=p_ref;
  perform wallet_post(r.org_id,case when p_charge then 'charge' else 'release' end,
    case when p_charge then 0 else p_amount end,-p_amount,p_event);
end$$;

create function create_payment(p_kind text,p_amount bigint default null,p_sender uuid default null) returns text
language plpgsql security definer set search_path=public as $$
declare o uuid := my_org(); s sender_ids; ref text := 'SW-'||replace(gen_random_uuid()::text,'-',''); amt bigint;
begin
  if not exists(select 1 from organisations where id=o and status='approved') then raise exception 'account not approved'; end if;
  if p_kind='topup' then
    if p_amount is null or p_amount<1000 then raise exception 'minimum top-up is GHS 10'; end if;
    amt:=p_amount; p_sender:=null;
  else
    select * into s from sender_ids where id=p_sender and org_id=o;
    if s.id is null then raise exception 'sender ID not found'; end if;
    if p_kind='sender_registration' and s.status='awaiting_payment' then amt:=5000;
    elsif p_kind='sender_renewal' and s.paid_until is not null and s.status<>'rejected' then amt:=4000;
    else raise exception 'payment not allowed now'; end if;
  end if;
  insert into payments(reference,org_id,kind,sender_id,amount) values(ref,o,p_kind,p_sender,amt);
  return ref;
end$$;

-- Called by the Paystack Edge Function only, after it checks the signature and verifies with Paystack.
create function apply_payment(p_ref text,p_amount bigint,p_currency text) returns text
language plpgsql security definer set search_path=public as $$
declare p payments;
begin
  select * into p from payments where reference=p_ref for update;
  if p.reference is null then return 'unknown'; end if;
  if p.status='paid' then return 'duplicate'; end if;
  if p_amount is distinct from p.amount or p_currency is distinct from 'GHS' then
    update payments set status='review' where reference=p_ref; return 'review'; end if;
  update payments set status='paid',paid_at=now() where reference=p_ref;
  if p.kind='topup' then perform wallet_post(p.org_id,'topup',p.amount,0,p_ref);
  else
    -- an early renewal adds a month to the current date; a late one starts today
    update sender_ids set paid_until=greatest(coalesce(paid_until,now()),now())+interval '1 month',
      status=case when status in('awaiting_payment','suspended','active') then 'active' else status end
    where id=p.sender_id;
  end if;
  return 'paid';
end$$;

create function request_sender_id(p_name text) returns uuid language sql security definer set search_path=public as
$$insert into sender_ids(org_id,name) values(my_org(),trim(p_name)) returning id$$;

create function admin_set_org(p_org uuid,p_status text,p_reason text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_admin() then raise exception 'admin only'; end if;
  update organisations set status=p_status where id=p_org;
  insert into audit_logs(admin_id,action,target,reason) values(auth.uid(),'org:'||p_status,p_org,p_reason);
end$$;

create function admin_set_sender(p_id uuid,p_status text,p_disabled boolean,p_reason text) returns void
language plpgsql security definer set search_path=public as $$
declare old sender_ids;
begin
  if not is_admin() then raise exception 'admin only'; end if;
  select * into strict old from sender_ids where id=p_id for update;
  if p_status='active' and (old.paid_until is null or old.paid_until<now()) then raise exception 'not paid up'; end if;
  update sender_ids set status=p_status,admin_disabled=p_disabled where id=p_id;
  insert into audit_logs(admin_id,action,target,reason)
  values(auth.uid(),format('sender:%s>%s disabled=%s',old.status,p_status,p_disabled),p_id,p_reason);
end$$;

-- Run daily by a scheduled job. Only the unpaid Sender ID is suspended.
create function suspend_overdue() returns int language sql security definer set search_path=public as $$
with x as(update sender_ids set status='suspended' where status='active'
  and paid_until + make_interval(days=>(select value from settings where key='grace_days'))<now() returning 1)
select count(*)::int from x$$;

-- Security: browsers may only READ their own rows. Every change goes through a function.
do $$declare t text; begin
  foreach t in array array['organisations','profiles','admins','wallets','wallet_ledger','reservations','sender_ids','payments','settings','audit_logs'] loop
    execute format('alter table %I enable row level security',t);
    execute format('revoke all on %I from anon,authenticated',t);
    execute format('grant select on %I to authenticated',t);
  end loop;
  foreach t in array array['wallets','wallet_ledger','reservations','sender_ids','payments','profiles'] loop
    execute format('create policy own on %I for select to authenticated using(org_id=my_org() or is_admin())',t);
  end loop;
end$$;
create policy own on organisations for select to authenticated using(id=my_org() or is_admin());
create policy own on admins for select to authenticated using(user_id=auth.uid());
create policy adm on audit_logs for select to authenticated using(is_admin());
create policy adm on settings for select to authenticated using(true);

revoke execute on all functions in schema public from public,anon,authenticated;
grant execute on function my_org(),is_admin(),create_payment(text,bigint,uuid),request_sender_id(text),
  admin_set_org(uuid,text,text),admin_set_sender(uuid,text,boolean,text) to authenticated;
grant execute on function reserve_credit(uuid,text,int),settle_credit(text,text,bigint,boolean),
  apply_payment(text,bigint,text),suspend_overdue() to service_role;

-- ===== 002_messaging.sql =====
-- Run after 001. Contacts, groups, templates, campaigns, send queue.
create function sms_segments(m text) returns int language plpgsql immutable as $$
declare gsm text := E'@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&''()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà';
  ext text := E'^{}\\[~]|€\f'; c text; uni boolean := false; total int:=0; parts int:=1; cur int:=0; w int; multi int;
  chars text[] := regexp_split_to_array(m,'');
begin
  foreach c in array chars loop if strpos(gsm||ext,c)=0 then uni:=true; end if; end loop;
  multi := case when uni then 67 else 153 end;
  foreach c in array chars loop
    w := case when uni then (case when ascii(c)>65535 then 2 else 1 end) else (case when strpos(ext,c)>0 then 2 else 1 end) end;
    total:=total+w; if cur+w>multi then parts:=parts+1; cur:=0; end if; cur:=cur+w;
  end loop;
  return case when total <= (case when uni then 70 else 160 end) then 1 else parts end;
end$$;

create function gh_phone() returns trigger language plpgsql as $$
declare d text := regexp_replace(new.phone,'[^0-9]','','g');
begin
  if d ~ '^0[25][0-9]{8}$' then d:='233'||substr(d,2); end if;
  if d !~ '^233[25][0-9]{8}$' then raise exception 'not a Ghana mobile number'; end if;
  new.phone:=d; return new;
end$$;

create table contacts(id uuid primary key default gen_random_uuid(), org_id uuid not null default my_org() references organisations,
  name text, phone text not null, opted_out boolean not null default false, consent_note text, custom jsonb not null default '{}',
  unique(org_id,phone), unique(org_id,id));
create trigger phone before insert or update on contacts for each row execute function gh_phone();
create table contact_groups(id uuid primary key default gen_random_uuid(), org_id uuid not null default my_org() references organisations,
  name text not null, unique(org_id,name), unique(org_id,id));
create table group_members(org_id uuid not null default my_org(), group_id uuid not null, contact_id uuid not null,
  primary key(group_id,contact_id),
  foreign key(org_id,group_id) references contact_groups(org_id,id) on delete cascade,
  foreign key(org_id,contact_id) references contacts(org_id,id) on delete cascade);
create table templates(id uuid primary key default gen_random_uuid(), org_id uuid not null default my_org() references organisations,
  name text not null, body text not null);

create table campaigns(id uuid primary key default gen_random_uuid(), org_id uuid not null references organisations,
  sender_id uuid not null references sender_ids, body text not null, scheduled_at timestamptz not null,
  status text not null default 'scheduled' check(status in('scheduled','sending','paused','done','cancelled')),
  pause_reason text, created_at timestamptz not null default now());
create table messages(id uuid primary key default gen_random_uuid(), campaign_id uuid not null references campaigns,
  org_id uuid not null references organisations, phone text not null, sender_name text not null, body text not null,
  segments int not null, cost bigint not null,
  status text not null default 'queued' check(status in('queued','processing','submitted','delivered','failed','rejected','unknown','cancelled')),
  provider_id text, claimed_at timestamptz, unique(campaign_id,phone));
create index on messages(status,campaign_id);
create index on messages(provider_id);

create function create_campaign(p_sender uuid,p_body text,p_group uuid,p_when timestamptz default now()) returns uuid
language plpgsql security definer set search_path=public as $$
declare o uuid:=my_org(); s sender_ids; cid uuid; price int; n int;
begin
  select * into s from sender_ids where id=p_sender and org_id=o and status='active' and not admin_disabled and paid_until is not null;
  if s.id is null then raise exception 'sender ID not active'; end if;
  if coalesce(length(trim(p_body)),0)=0 or length(p_body)>1000 then raise exception 'message must be 1-1000 characters'; end if;
  select value into price from settings where key='segment_price';
  insert into campaigns(org_id,sender_id,body,scheduled_at) values(o,s.id,p_body,coalesce(p_when,now())) returning id into cid;
  insert into messages(campaign_id,org_id,phone,sender_name,body,segments,cost)
  select cid,o,c.phone,s.name,b.body,sms_segments(b.body),sms_segments(b.body)*price
  from group_members g join contacts c on c.id=g.contact_id
  cross join lateral (select replace(p_body,'{name}',coalesce(c.name,'')) body) b
  where g.group_id=p_group and g.org_id=o and not c.opted_out;
  select sum(segments) into n from messages where campaign_id=cid;
  if n is null then raise exception 'no eligible recipients'; end if;
  perform reserve_credit(o,cid::text,n);
  return cid;
end$$;

create function set_campaign(p_id uuid,p_action text) returns void language plpgsql security definer set search_path=public as $$
declare c campaigns; back bigint;
begin
  select * into c from campaigns where id=p_id and (org_id=my_org() or is_admin()) for update;
  if c.id is null or c.status in('done','cancelled') then raise exception 'campaign cannot be changed'; end if;
  if p_action='pause' then update campaigns set status='paused' where id=p_id;
  elsif p_action='resume' then update campaigns set status='scheduled',pause_reason=null where id=p_id;
  elsif p_action='cancel' then
    update campaigns set status='cancelled' where id=p_id;
    with x as(update messages set status='cancelled' where campaign_id=p_id and status='queued' returning cost)
    select sum(cost) into back from x;
    if back>0 then perform settle_credit(p_id::text,'cancel:'||p_id,back,false); end if;
  else raise exception 'unknown action'; end if;
end$$;

-- Worker: takes a batch. SKIP LOCKED means two workers never get the same message.
create function claim_messages(p_limit int default 100) returns setof messages language plpgsql security definer set search_path=public as $$
begin
  update campaigns c set status='paused',pause_reason='Sender ID is not active' from sender_ids s
    where s.id=c.sender_id and c.status in('scheduled','sending') and (s.status<>'active' or s.admin_disabled);
  -- a crashed worker may already have sent these, so they are never sent again automatically
  update messages set status='unknown' where status='processing' and claimed_at<now()-interval '10 minutes';
  update campaigns set status='sending' where status='scheduled' and scheduled_at<=now();
  return query update messages set status='processing',claimed_at=now() where id in(
    select m.id from messages m join campaigns c on c.id=m.campaign_id
    where m.status='queued' and c.status='sending' limit p_limit for update of m skip locked) returning *;
end$$;

-- outcome: submitted (charge), rejected (refund), retry (provider did not take it), unknown (keep money held)
create function record_result(p_msg uuid,p_outcome text,p_provider_id text default null) returns void
language plpgsql security definer set search_path=public as $$
declare m messages; c campaigns; o text:=p_outcome;
begin
  select campaign_id into m.campaign_id from messages where id=p_msg;
  select * into c from campaigns where id=m.campaign_id for update;
  select * into m from messages where id=p_msg for update;
  if m.id is null or m.status not in('processing','unknown') then return; end if;
  if o='retry' then o:=case when c.status='cancelled' then 'cancelled' else 'queued' end; end if;
  update messages set status=o,provider_id=coalesce(p_provider_id,provider_id) where id=p_msg;
  if o in('submitted','rejected','cancelled') then
    perform settle_credit(m.campaign_id::text,'msg:'||p_msg,m.cost,o='submitted'); end if;
  update campaigns set status='done' where id=c.id and status='sending'
    and not exists(select 1 from messages where campaign_id=c.id and status in('queued','processing'));
end$$;

do $$declare t text; begin
  foreach t in array array['contacts','contact_groups','group_members','templates','campaigns','messages'] loop
    execute format('alter table %I enable row level security',t);
    execute format('revoke all on %I from anon,authenticated',t);
    if t in('campaigns','messages') then
      execute format('grant select on %I to authenticated',t);
      execute format('create policy own on %I for select to authenticated using(org_id=my_org() or is_admin())',t);
    else
      execute format('grant select,insert,update,delete on %I to authenticated',t);
      execute format('create policy own on %I to authenticated using(org_id=my_org()) with check(org_id=my_org())',t);
    end if;
  end loop;
end$$;
revoke execute on function create_campaign(uuid,text,uuid,timestamptz),set_campaign(uuid,text),claim_messages(int),record_result(uuid,text,text) from public,anon,authenticated;
grant execute on function create_campaign(uuid,text,uuid,timestamptz),set_campaign(uuid,text) to authenticated;
grant execute on function claim_messages(int),record_result(uuid,text,text) to service_role;

-- ===== 003_delivery.sql =====
-- Run after 002. Delivery reports. A failed delivery is NOT auto-refunded (the provider may have billed it).
create function mark_delivery(p_provider_id text,p_status text) returns void language sql security definer set search_path=public as $$
update messages set status=p_status where provider_id=p_provider_id and p_status in('delivered','failed') and status in('submitted','unknown')$$;
revoke execute on function mark_delivery(text,text) from public,anon,authenticated;
grant execute on function mark_delivery(text,text) to service_role;
grant select,update on campaigns to service_role;

-- ===== 004_admin.sql =====
-- Run after 003. Admin tools. Also stops a suspended customer's queued campaigns.
create function block_unapproved_resume() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.status in('scheduled','sending') and not exists(select 1 from organisations where id=new.org_id and status='approved')
  then raise exception 'account not approved'; end if;
  return new;
end$$;
create trigger approved_only before update of status on campaigns for each row execute function block_unapproved_resume();
create function pause_on_suspend() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.status<>'approved' then update campaigns set status='paused',pause_reason='Account is '||new.status
    where org_id=new.id and status in('scheduled','sending'); end if;
  return new;
end$$;
create trigger pause_campaigns after update of status on organisations for each row execute function pause_on_suspend();

create function admin_adjust(p_org uuid,p_amount bigint,p_reason text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_admin() then raise exception 'admin only'; end if;
  if coalesce(length(trim(p_reason)),0)<5 then raise exception 'write a reason'; end if;
  if coalesce(p_amount,0)=0 then raise exception 'amount cannot be zero'; end if;
  perform wallet_post(p_org,'adjustment',p_amount,0,'adj:'||gen_random_uuid());
  insert into audit_logs(admin_id,action,target,reason) values(auth.uid(),'adjust:'||p_amount,p_org,p_reason);
end$$;

create function admin_overview() returns json language plpgsql security definer set search_path=public as $$
begin
  if not is_admin() then raise exception 'admin only'; end if;
  return json_build_object(
    'customers',(select count(*) from organisations),
    'pending',(select count(*) from organisations where status='pending'),
    'sms_revenue',(select coalesce(sum(cost),0) from messages where status in('submitted','delivered','failed')),
    'registration_revenue',(select coalesce(sum(amount),0) from payments where status='paid' and kind='sender_registration'),
    'renewal_revenue',(select coalesce(sum(amount),0) from payments where status='paid' and kind='sender_renewal'),
    'wallet_liability',(select coalesce(sum(balance+reserved),0) from wallets),
    'payments_to_review',(select count(*) from payments where status='review'));
end$$;
revoke execute on function admin_adjust(uuid,bigint,text),admin_overview(),block_unapproved_resume(),pause_on_suspend() from public,anon,authenticated;
grant execute on function admin_adjust(uuid,bigint,text),admin_overview() to authenticated;

-- ===== 005_support.sql =====
-- Run after 004. Support tickets. Nothing here can be deleted or edited from the browser.
create table tickets(id uuid primary key default gen_random_uuid(), number bigint generated always as identity unique,
  org_id uuid not null references organisations, category text not null, subject text not null check(length(subject) between 3 and 120),
  reference text, status text not null default 'open' check(status in('open','in_progress','awaiting_customer','resolved','closed')),
  assigned_to uuid, created_at timestamptz not null default now(), updated_at timestamptz not null default now());
create table ticket_messages(id bigint generated always as identity primary key, ticket_id uuid not null references tickets,
  org_id uuid not null references organisations, from_staff boolean not null, internal boolean not null default false,
  body text not null check(length(body) between 1 and 4000), created_at timestamptz not null default now());

create function open_ticket(p_category text,p_subject text,p_body text,p_reference text default null) returns uuid
language plpgsql security definer set search_path=public as $$
declare t uuid; o uuid:=my_org();
begin
  if (select count(*) from tickets where org_id=o and created_at>now()-interval '1 day')>=10
    then raise exception 'too many tickets today. Please call support'; end if;
  insert into tickets(org_id,category,subject,reference) values(o,p_category,trim(p_subject),left(p_reference,100)) returning id into t;
  insert into ticket_messages(ticket_id,org_id,from_staff,body) values(t,o,false,trim(p_body));
  return t;
end$$;

-- A customer reply reopens the ticket, even if it was resolved or closed.
create function reply_ticket(p_id uuid,p_body text,p_internal boolean default false) returns void
language plpgsql security definer set search_path=public as $$
declare t tickets; staff boolean:=is_admin();
begin
  select * into t from tickets where id=p_id and (org_id=my_org() or staff) for update;
  if t.id is null then raise exception 'ticket not found'; end if;
  if p_internal and not staff then raise exception 'admin only'; end if;
  insert into ticket_messages(ticket_id,org_id,from_staff,internal,body) values(t.id,t.org_id,staff,p_internal,trim(p_body));
  if not p_internal then
    update tickets set status=case when staff then 'awaiting_customer' else 'open' end,updated_at=now() where id=t.id;
  end if;
end$$;

create function set_ticket(p_id uuid,p_status text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_admin() then raise exception 'admin only'; end if;
  update tickets set status=p_status,assigned_to=coalesce(assigned_to,auth.uid()),updated_at=now() where id=p_id;
  insert into audit_logs(admin_id,action,target) values(auth.uid(),'ticket:'||p_status,p_id);
end$$;

alter table tickets enable row level security;
alter table ticket_messages enable row level security;
revoke all on tickets,ticket_messages from anon,authenticated;
grant select on tickets,ticket_messages to authenticated;
create policy own on tickets for select to authenticated using(org_id=my_org() or is_admin());
create policy own on ticket_messages for select to authenticated using(is_admin() or (org_id=my_org() and not internal));
revoke execute on function open_ticket(text,text,text,text),reply_ticket(uuid,text,boolean),set_ticket(uuid,text) from public,anon,authenticated;
grant execute on function open_ticket(text,text,text,text),reply_ticket(uuid,text,boolean),set_ticket(uuid,text) to authenticated;

-- ===== 006_extras.sql =====
-- Run after 005. Notifications and public sign-up links.
create table notifications(id bigint generated always as identity primary key, org_id uuid not null references organisations,
  body text not null, read boolean not null default false, dedupe text unique, created_at timestamptz not null default now());
create function note(o uuid,b text,k text default null) returns void language sql security definer set search_path=public as
$$insert into notifications(org_id,body,dedupe) values(o,b,k) on conflict(dedupe) do nothing$$;
create function notify_change() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if tg_table_name='ticket_messages' then
    if new.from_staff and not new.internal then perform note(new.org_id,'Support replied to your ticket'); end if;
  elsif new.status is distinct from old.status then
    if tg_table_name='organisations' then perform note(new.id,'Your account is now '||new.status);
    elsif tg_table_name='sender_ids' then perform note(new.org_id,'Sender ID '||new.name||': '||replace(new.status,'_',' '));
    elsif tg_table_name='payments' then perform note(new.org_id,'Payment '||new.reference||': '||new.status);
    elsif new.status in('done','paused') then perform note(new.org_id,'A campaign is now '||new.status);
    end if;
  end if;
  return new;
end$$;
create trigger n after update on organisations for each row execute function notify_change();
create trigger n after update on sender_ids for each row execute function notify_change();
create trigger n after update on payments for each row execute function notify_change();
create trigger n after update on campaigns for each row execute function notify_change();
create trigger n after insert on ticket_messages for each row execute function notify_change();
-- schedule daily: in-app renewal reminders 7, 3 and 0 days before
create function remind_renewals() returns void language sql security definer set search_path=public as $$
select note(org_id,'Sender ID '||name||' is due on '||paid_until::date,id||':'||paid_until::date||':'||(paid_until::date-current_date))
from sender_ids where status='active' and paid_until::date-current_date in(7,3,0)$$;

create table signup_links(code text primary key default replace(gen_random_uuid()::text,'-',''), org_id uuid not null default my_org(),
  group_id uuid not null, title text not null, active boolean not null default true, expires_at timestamptz,
  foreign key(org_id,group_id) references contact_groups(org_id,id) on delete cascade);
create table signup_log(code text not null, at timestamptz not null default now());

create function join_info(p_code text) returns text language sql stable security definer set search_path=public as $$
select l.title||' ('||o.name||')' from signup_links l join organisations o on o.id=l.org_id
where l.code=p_code and l.active and o.status='approved' and (l.expires_at is null or l.expires_at>now())$$;
create function join_submit(p_code text,p_name text,p_phone text,p_consent boolean) returns void
language plpgsql security definer set search_path=public as $$
declare l signup_links; cid uuid; d text:=regexp_replace(p_phone,'[^0-9]','','g');
begin
  if join_info(p_code) is null then raise exception 'this link is closed'; end if;
  if p_consent is not true then raise exception 'consent is required'; end if;
  select * into l from signup_links where code=p_code for update;
  if (select count(*) from signup_log where code=p_code and at>now()-interval '1 hour')>=200 then raise exception 'busy, try later'; end if;
  insert into signup_log(code) values(p_code);
  if d ~ '^0[25][0-9]{8}$' then d:='233'||substr(d,2); end if;
  -- an existing contact keeps its name and opt-out choice
  insert into contacts(org_id,name,phone,consent_note) values(l.org_id,left(trim(p_name),80),d,'sign-up link '||now()::date)
    on conflict(org_id,phone) do nothing;
  select id into cid from contacts where org_id=l.org_id and phone=d;
  insert into group_members values(l.org_id,l.group_id,cid) on conflict do nothing;
end$$;

alter table notifications enable row level security; alter table signup_links enable row level security; alter table signup_log enable row level security;
revoke all on notifications,signup_links,signup_log from anon,authenticated;
grant select,update(read) on notifications to authenticated;
grant select,insert,update,delete on signup_links to authenticated;
create policy own on notifications to authenticated using(org_id=my_org());
create policy own on signup_links to authenticated using(org_id=my_org()) with check(org_id=my_org());
revoke execute on function note(uuid,text,text),notify_change(),remind_renewals(),join_info(text),join_submit(text,text,text,boolean) from public,anon,authenticated;
grant execute on function join_info(text),join_submit(text,text,text,boolean) to anon,authenticated;

-- ===== 007_files_profile.sql =====
-- Run after 006. Private uploads (PDF, PNG, JPG up to 5 MB) and profile editing.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('docs','docs',false,5242880,array['application/pdf','image/png','image/jpeg']) on conflict do nothing;
create policy sw_upload on storage.objects for insert to authenticated
  with check(bucket_id='docs' and ((storage.foldername(name))[1]=public.my_org()::text or public.is_admin()));
create policy sw_read on storage.objects for select to authenticated
  using(bucket_id='docs' and ((storage.foldername(name))[1]=public.my_org()::text or public.is_admin()));
create function update_profile(p_name text,p_phone text,p_org text) returns void language plpgsql security definer set search_path=public as $$
begin
  if length(trim(p_org))<2 then raise exception 'organisation name is required'; end if;
  update profiles set full_name=trim(p_name),phone=trim(p_phone) where id=auth.uid();
  update organisations set name=trim(p_org) where id=my_org() and status='pending';
end$$;
revoke execute on function update_profile(text,text,text) from public,anon,authenticated;
grant execute on function update_profile(text,text,text) to authenticated;

-- ===== 008_fixes.sql =====
-- Run after 007. 1) campaigns paused near the end could stay "sending" forever. 2) admins can settle "unknown" messages.
create function finish_campaigns() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.status='scheduled' and old.status='paused'
     and not exists(select 1 from messages where campaign_id=new.id and status in('queued','processing'))
  then new.status:='done'; end if;
  return new;
end$$;
create trigger finish before update of status on campaigns for each row execute function finish_campaigns();

-- Use only after checking Arkesel's report. charge=true: it was sent. false: it was not, money returns.
create function admin_resolve_unknown(p_campaign uuid,p_charge boolean,p_reason text) returns int
language plpgsql security definer set search_path=public as $$
declare m record; n int:=0;
begin
  if not is_admin() then raise exception 'admin only'; end if;
  if coalesce(length(trim(p_reason)),0)<5 then raise exception 'write a reason'; end if;
  for m in select id from messages where campaign_id=p_campaign and status='unknown' loop
    perform record_result(m.id,case when p_charge then 'submitted' else 'rejected' end); n:=n+1;
  end loop;
  insert into audit_logs(admin_id,action,target,reason) values(auth.uid(),format('resolve:%s charge=%s',n,p_charge),p_campaign,p_reason);
  return n;
end$$;
revoke execute on function finish_campaigns(),admin_resolve_unknown(uuid,boolean,text) from public,anon,authenticated;
grant execute on function admin_resolve_unknown(uuid,boolean,text) to authenticated;

-- ===== SCHEDULED JOBS: run separately, after deploying the functions =====
-- Enable pg_cron and pg_net, replace the CAPITAL values, remove the leading -- and run.
-- select cron.schedule('sw-send','* * * * *', $$select net.http_post(url:='https://aibrkgmkybbirbkpgrgk.supabase.co/functions/v1/api',
--   headers:='{"x-cron-secret":"YOUR-CRON-SECRET"}'::jsonb, timeout_milliseconds:=60000)$$);
-- select cron.schedule('sw-suspend','5 0 * * *','select public.suspend_overdue()');
-- select cron.schedule('sw-remind','0 8 * * *','select public.remind_renewals()');

-- ===== 009_remaining =====
create table support_staff(user_id uuid primary key references auth.users on delete cascade, name text not null);
create function is_staff() returns boolean language sql stable security definer set search_path=public as
$$select is_admin() or exists(select 1 from support_staff where user_id=auth.uid())$$;
alter table support_staff enable row level security; revoke all on support_staff from anon,authenticated;
grant select,insert,delete on support_staff to authenticated;
create policy r on support_staff for select to authenticated using(is_staff());
create policy w on support_staff to authenticated using(is_admin()) with check(is_admin());
create policy staff on tickets for select to authenticated using(is_staff());
create policy staff on ticket_messages for select to authenticated using(is_staff());
create policy staff on organisations for select to authenticated using(is_staff());
create policy sw_staff_files on storage.objects for select to authenticated using(bucket_id='docs' and public.is_staff() and name like '%/tickets/%');

create or replace function reply_ticket(p_id uuid,p_body text,p_internal boolean default false) returns void
language plpgsql security definer set search_path=public as $$
declare t tickets; staff boolean:=is_staff();
begin
  select * into t from tickets where id=p_id and (org_id=my_org() or staff) for update;
  if t.id is null then raise exception 'ticket not found'; end if;
  if p_internal and not staff then raise exception 'staff only'; end if;
  insert into ticket_messages(ticket_id,org_id,from_staff,internal,body) values(t.id,t.org_id,staff,p_internal,trim(p_body));
  if not p_internal then update tickets set status=case when staff then 'awaiting_customer' else 'open' end,updated_at=now() where id=t.id; end if;
end$$;
create or replace function set_ticket(p_id uuid,p_status text) returns void language plpgsql security definer set search_path=public as $$
begin
  if not is_staff() then raise exception 'staff only'; end if;
  update tickets set status=p_status,updated_at=now() where id=p_id;
  insert into audit_logs(admin_id,action,target) values(auth.uid(),'ticket:'||p_status,p_id);
end$$;
create function assign_ticket(p_id uuid,p_user uuid) returns void language plpgsql security definer set search_path=public as $$
begin
  if not is_staff() then raise exception 'staff only'; end if;
  if p_user is not null and not exists(select 1 from support_staff where user_id=p_user) then raise exception 'not support staff'; end if;
  update tickets set assigned_to=p_user,updated_at=now() where id=p_id;
end$$;

-- {name} plus any custom field such as {class}
create function personalise(body text,p_name text,fields jsonb) returns text language plpgsql immutable as $$
declare r record; t text:=replace(body,'{name}',coalesce(p_name,''));
begin
  for r in select * from jsonb_each_text(fields) loop t:=replace(t,'{'||r.key||'}',coalesce(r.value,'')); end loop;
  return t;
end$$;
do $$begin execute replace(pg_get_functiondef('create_campaign(uuid,text,uuid,timestamptz)'::regprocedure),
  $q$replace(p_body,'{name}',coalesce(c.name,''))$q$,'personalise(p_body,c.name,c.custom)'); end$$;

-- reminders by SMS/email: each is handed to the worker once only
alter table notifications add external_sent_at timestamptz;
create function claim_reminders() returns table(phone text,email text,body text) language sql security definer set search_path=public as $$
with x as(update notifications set external_sent_at=now() where external_sent_at is null and notifications.body like 'Sender ID%'
  and created_at>now()-interval '2 days' returning org_id,notifications.body)
select p.phone,u.email::text,x.body from x join profiles p on p.org_id=x.org_id join auth.users u on u.id=p.id$$;

-- money estimates. Costs are in hundredths: 300 = 3 pesewas per segment, 195 = 1.95% Paystack fee
insert into settings values('provider_cost_x100',300),('paystack_fee_x100',195) on conflict do nothing;
create function admin_finance(p_from date,p_to date) returns json language plpgsql security definer set search_path=public as $$
declare sms bigint; seg bigint; reg bigint; ren bigint; top bigint; prov numeric; fee numeric;
begin
  if not is_admin() then raise exception 'admin only'; end if;
  select coalesce(sum(cost),0),coalesce(sum(segments),0) into sms,seg from messages
    where status in('submitted','delivered','failed') and claimed_at::date between p_from and p_to;
  select coalesce(sum(amount) filter(where kind='sender_registration'),0),coalesce(sum(amount) filter(where kind='sender_renewal'),0),
    coalesce(sum(amount) filter(where kind='topup'),0) into reg,ren,top from payments where status='paid' and paid_at::date between p_from and p_to;
  prov:=seg*(select value from settings where key='provider_cost_x100')/100.0;
  fee:=(reg+ren+top)*(select value from settings where key='paystack_fee_x100')/10000.0;
  return json_build_object('SMS revenue',sms,'Sender ID registrations',reg,'Sender ID renewals',ren,'Arkesel cost (estimate)',round(prov),
    'Paystack fees (estimate)',round(fee),'Estimated gross profit',round(sms+reg+ren-prov-fee),'Top-ups received (not revenue)',top,
    'Wallet adjustments',(select coalesce(sum(amount),0) from wallet_ledger where kind='adjustment' and created_at::date between p_from and p_to),
    'Owed to customers now',(select coalesce(sum(balance+reserved),0) from wallets));
end$$;

revoke execute on function join_submit(text,text,text,boolean) from anon,authenticated;
grant execute on function join_submit(text,text,text,boolean) to service_role;
revoke execute on function is_staff(),assign_ticket(uuid,uuid),personalise(text,text,jsonb),claim_reminders(),admin_finance(date,date) from public,anon,authenticated;
grant execute on function is_staff(),assign_ticket(uuid,uuid),admin_finance(date,date) to authenticated;
grant execute on function claim_reminders() to service_role;

create function set_provider_cost(p_value int) returns void language plpgsql security definer set search_path=public as $$
begin
  if not is_admin() or p_value is null or p_value<0 then raise exception 'not allowed'; end if;
  update settings set value=p_value where key='provider_cost_x100';
  insert into audit_logs(admin_id,action) values(auth.uid(),'provider_cost:'||p_value);
end$$;
revoke execute on function set_provider_cost(int) from public,anon,authenticated;
grant execute on function set_provider_cost(int) to authenticated;

-- ===== record that each customer accepted the Terms =====
alter table public.profiles add column terms_accepted_at timestamptz;
create function public.stamp_terms() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if exists(select 1 from auth.users where id=new.id and raw_user_meta_data->>'terms' is not null) then new.terms_accepted_at:=now(); end if;
  return new;
end$$;
create trigger terms before insert on public.profiles for each row execute function public.stamp_terms();
revoke execute on function public.stamp_terms() from public,anon,authenticated;
