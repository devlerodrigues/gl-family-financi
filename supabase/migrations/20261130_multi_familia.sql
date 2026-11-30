-- =====================================================================
-- GL Family: separação por família (multi-tenant)
-- Data: 2026-11-30
--
-- O que faz:
--   0. Backup dos dados atuais no schema backup_glf_20261130 (sem acesso pela API)
--   1. Cria families, family_members e family_invites
--   2. Cria a família atual e coloca os 2 usuários como admin
--   3. Adiciona family_id nas tabelas de dados e preenche com a família atual
--   4. Troca as chaves únicas globais por chaves por família
--   5. Reescreve as funções de acesso (current_family_id, is_family_user, is_family_admin)
--   6. Reescreve as políticas RLS para filtrar por família
--   7. Ajusta as funções RPC (metas, papéis, push, WhatsApp)
--   8. Cria RPCs de onboarding (criar família)
--   9. Liga o gatilho de perfil no cadastro e fecha permissões
--
-- Uma pessoa pertence a UMA família (unique em family_members.user_id).
-- O app continua funcionando sem mudança: family_id tem default current_family_id().
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 0. Backup
-- ---------------------------------------------------------------------
create schema if not exists backup_glf_20261130;
revoke all on schema backup_glf_20261130 from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array[
    'transactions','scheduled_bills','family_card_charges','family_card_payments',
    'family_card_limit_snapshots','family_category_budgets','family_expense_categories',
    'family_savings_goals','financial_accounts','family_user_profiles','card_statement_lines',
    'family_alert_settings','family_push_subscriptions','family_wa_links','family_wa_drafts'
  ] loop
    execute format('create table backup_glf_20261130.%I as table public.%I', t, t);
  end loop;
  -- funções e políticas atuais, para poder reverter
  create table backup_glf_20261130._funcoes as
    select p.proname, pg_get_functiondef(p.oid) as def
    from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f';
  create table backup_glf_20261130._politicas as
    select * from pg_policies where schemaname = 'public';
end $$;

revoke all on all tables in schema backup_glf_20261130 from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 1. Tabelas de família
-- ---------------------------------------------------------------------
create table public.families (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 2 and 80),
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table public.family_members (
  family_id uuid not null references public.families(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null default 'member' check (role in ('admin','member')),
  created_at timestamptz not null default now(),
  primary key (family_id, user_id),
  constraint family_members_one_family_per_user unique (user_id)
);

create table public.family_invites (
  id uuid primary key default gen_random_uuid(),
  family_id uuid not null references public.families(id) on delete cascade,
  email text not null,
  role text not null default 'member' check (role in ('admin','member')),
  invited_by uuid references auth.users(id) on delete set null,
  invited_user uuid references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  accepted_at timestamptz
);

alter table public.families enable row level security;
alter table public.family_members enable row level security;
alter table public.family_invites enable row level security;

-- ---------------------------------------------------------------------
-- 2. Família atual (os 2 usuários existentes, ambos admin hoje)
-- ---------------------------------------------------------------------
insert into public.families (id, name, created_by)
select gen_random_uuid(), 'Família GL', p.id
from public.family_user_profiles p
where p.role = 'admin'
order by p.created_at
limit 1;

insert into public.family_members (family_id, user_id, role)
select (select id from public.families limit 1), p.id, p.role
from public.family_user_profiles p;

-- ---------------------------------------------------------------------
-- 3. Funções de acesso (antes das colunas, pois o default usa a função)
-- ---------------------------------------------------------------------
create or replace function public.current_family_id()
returns uuid language sql stable security definer set search_path to ''
as $$ select m.family_id from public.family_members m where m.user_id = auth.uid() $$;

create or replace function public.is_family_user()
returns boolean language sql stable security definer set search_path to ''
as $$ select exists (select 1 from public.family_members m where m.user_id = auth.uid()) $$;

create or replace function public.is_family_admin()
returns boolean language sql stable security definer set search_path to ''
as $$ select exists (select 1 from public.family_members m where m.user_id = auth.uid() and m.role = 'admin') $$;

-- ---------------------------------------------------------------------
-- 4. family_id nas tabelas de dados
-- ---------------------------------------------------------------------
do $$
declare
  t text;
  fam uuid := (select id from public.families limit 1);
begin
  foreach t in array array[
    'transactions','scheduled_bills','family_card_charges','family_card_payments',
    'family_card_limit_snapshots','family_category_budgets','family_expense_categories',
    'family_savings_goals','financial_accounts','card_statement_lines'
  ] loop
    execute format('alter table public.%I add column family_id uuid', t);
    -- gatilhos de validação desligados só durante o preenchimento (o editor SQL não tem usuário logado)
    execute format('alter table public.%I disable trigger user', t);
    execute format('update public.%I set family_id = %L', t, fam);
    execute format('alter table public.%I enable trigger user', t);
    execute format('alter table public.%I alter column family_id set not null', t);
    execute format('alter table public.%I alter column family_id set default public.current_family_id()', t);
    execute format('alter table public.%I add constraint %I foreign key (family_id) references public.families(id) on delete cascade', t, t || '_family_id_fkey');
    execute format('create index %I on public.%I (family_id)', t || '_family_id_idx', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 5. Chaves únicas por família (antes eram globais)
-- ---------------------------------------------------------------------
alter table public.family_category_budgets drop constraint family_category_budgets_month_category_key;
alter table public.family_category_budgets add constraint family_category_budgets_family_month_category_key unique (family_id, month, category);

drop index public.family_one_payment_per_statement;
create unique index family_one_payment_per_statement on public.family_card_payments (family_id, card, statement_due);

drop index public.family_expense_categories_owner_name_uq;
create unique index family_expense_categories_family_name_uq on public.family_expense_categories (family_id, lower(btrim(name)));

-- ---------------------------------------------------------------------
-- 6. Gatilhos de integridade
-- ---------------------------------------------------------------------
create or replace function public.family_protect_record_owner()
returns trigger language plpgsql set search_path to 'public'
as $function$
begin
  if new.owner_id is distinct from old.owner_id then
    raise exception 'Não é permitido transferir a propriedade do lançamento';
  end if;
  if new.family_id is distinct from old.family_id then
    raise exception 'Não é permitido mover o lançamento para outra família';
  end if;
  return new;
end
$function$;

create or replace function public.assert_own_financial_refs()
returns trigger language plpgsql set search_path to 'public'
as $function$
begin
  if not public.is_family_user() then raise exception 'Acesso familiar necessário'; end if;
  if not exists (select 1 from public.financial_accounts a where a.id = new.account_id and a.family_id = new.family_id) then
    raise exception 'Conta financeira não encontrada';
  end if;
  if tg_table_name = 'transactions' and new.category_id is not null
     and not exists (select 1 from public.categories c where c.id = new.category_id and c.owner_id = new.owner_id and c.kind = new.kind) then
    raise exception 'Categoria não pertence ao usuário';
  end if;
  return new;
end
$function$;
-- recurring_rules não tem family_id: o gatilho só roda para transactions daqui em diante
drop trigger if exists recurring_own_refs on public.recurring_rules;

-- ---------------------------------------------------------------------
-- 7. Políticas RLS por família
-- ---------------------------------------------------------------------
-- transactions
drop policy family_transactions_select on public.transactions;
drop policy family_transactions_insert on public.transactions;
drop policy family_transactions_update on public.transactions;
drop policy family_transactions_admin_delete on public.transactions;
create policy family_transactions_select on public.transactions for select to authenticated
  using (family_id = public.current_family_id());
create policy family_transactions_insert on public.transactions for insert to authenticated
  with check (family_id = public.current_family_id() and owner_id = auth.uid());
create policy family_transactions_update on public.transactions for update to authenticated
  using (family_id = public.current_family_id()) with check (family_id = public.current_family_id());
create policy family_transactions_admin_delete on public.transactions for delete to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());

-- scheduled_bills
drop policy family_bills_select on public.scheduled_bills;
drop policy family_bills_insert on public.scheduled_bills;
drop policy family_bills_update on public.scheduled_bills;
create policy family_bills_select on public.scheduled_bills for select to authenticated
  using (family_id = public.current_family_id());
create policy family_bills_insert on public.scheduled_bills for insert to authenticated
  with check (family_id = public.current_family_id() and owner_id = auth.uid());
create policy family_bills_update on public.scheduled_bills for update to authenticated
  using (family_id = public.current_family_id()) with check (family_id = public.current_family_id());

-- family_card_charges
drop policy family_card_charges_select on public.family_card_charges;
drop policy family_card_charges_insert on public.family_card_charges;
drop policy family_card_charges_update on public.family_card_charges;
drop policy family_card_charges_delete on public.family_card_charges;
create policy family_card_charges_select on public.family_card_charges for select to authenticated
  using (family_id = public.current_family_id());
create policy family_card_charges_insert on public.family_card_charges for insert to authenticated
  with check (family_id = public.current_family_id() and owner_id = auth.uid());
create policy family_card_charges_update on public.family_card_charges for update to authenticated
  using (family_id = public.current_family_id()) with check (family_id = public.current_family_id());
create policy family_card_charges_delete on public.family_card_charges for delete to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());

-- family_card_payments
drop policy family_card_payments_select on public.family_card_payments;
drop policy family_card_payments_insert on public.family_card_payments;
drop policy family_card_payments_update on public.family_card_payments;
drop policy family_card_payments_delete on public.family_card_payments;
create policy family_card_payments_select on public.family_card_payments for select to authenticated
  using (family_id = public.current_family_id());
create policy family_card_payments_insert on public.family_card_payments for insert to authenticated
  with check (family_id = public.current_family_id() and owner_id = auth.uid());
create policy family_card_payments_update on public.family_card_payments for update to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin())
  with check (family_id = public.current_family_id() and public.is_family_admin());
create policy family_card_payments_delete on public.family_card_payments for delete to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());

-- family_card_limit_snapshots
drop policy family_card_limits_select on public.family_card_limit_snapshots;
drop policy family_card_limits_admin_insert on public.family_card_limit_snapshots;
drop policy family_card_limits_admin_update on public.family_card_limit_snapshots;
create policy family_card_limits_select on public.family_card_limit_snapshots for select to authenticated
  using (family_id = public.current_family_id());
create policy family_card_limits_admin_insert on public.family_card_limit_snapshots for insert to authenticated
  with check (family_id = public.current_family_id() and public.is_family_admin() and owner_id = auth.uid());
create policy family_card_limits_admin_update on public.family_card_limit_snapshots for update to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin())
  with check (family_id = public.current_family_id() and public.is_family_admin());

-- family_category_budgets
drop policy family_budget_read on public.family_category_budgets;
drop policy family_budget_add on public.family_category_budgets;
drop policy family_budget_change on public.family_category_budgets;
drop policy family_budget_delete on public.family_category_budgets;
create policy family_budget_read on public.family_category_budgets for select to authenticated
  using (family_id = public.current_family_id());
create policy family_budget_add on public.family_category_budgets for insert to authenticated
  with check (family_id = public.current_family_id() and created_by = auth.uid());
create policy family_budget_change on public.family_category_budgets for update to authenticated
  using (family_id = public.current_family_id()) with check (family_id = public.current_family_id());
create policy family_budget_delete on public.family_category_budgets for delete to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());

-- family_expense_categories
drop policy family_categories_select on public.family_expense_categories;
drop policy family_categories_insert on public.family_expense_categories;
create policy family_categories_select on public.family_expense_categories for select to authenticated
  using (family_id = public.current_family_id());
create policy family_categories_insert on public.family_expense_categories for insert to authenticated
  with check (family_id = public.current_family_id() and owner_id = auth.uid());

-- family_savings_goals
drop policy family_goal_read on public.family_savings_goals;
drop policy family_goal_add on public.family_savings_goals;
drop policy family_goal_change on public.family_savings_goals;
drop policy family_goal_delete on public.family_savings_goals;
create policy family_goal_read on public.family_savings_goals for select to authenticated
  using (family_id = public.current_family_id());
create policy family_goal_add on public.family_savings_goals for insert to authenticated
  with check (family_id = public.current_family_id() and created_by = auth.uid());
create policy family_goal_change on public.family_savings_goals for update to authenticated
  using (family_id = public.current_family_id()) with check (family_id = public.current_family_id());
create policy family_goal_delete on public.family_savings_goals for delete to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());

-- financial_accounts
drop policy family_accounts_select on public.financial_accounts;
drop policy family_accounts_admin_insert on public.financial_accounts;
drop policy family_accounts_admin_update on public.financial_accounts;
drop policy family_accounts_admin_delete on public.financial_accounts;
create policy family_accounts_select on public.financial_accounts for select to authenticated
  using (family_id = public.current_family_id());
create policy family_accounts_admin_insert on public.financial_accounts for insert to authenticated
  with check (family_id = public.current_family_id() and public.is_family_admin() and owner_id = auth.uid());
create policy family_accounts_admin_update on public.financial_accounts for update to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin())
  with check (family_id = public.current_family_id() and public.is_family_admin());
create policy family_accounts_admin_delete on public.financial_accounts for delete to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());

-- card_statement_lines (continua por dono; family_id só para consistência)
drop policy own_lines_write on public.card_statement_lines;
create policy own_lines_write on public.card_statement_lines for insert to authenticated
  with check (owner_id = auth.uid() and family_id = public.current_family_id());

-- family_user_profiles: só enxerga quem é da mesma família
drop policy family_profiles_read on public.family_user_profiles;
create policy family_profiles_read on public.family_user_profiles for select to authenticated
  using (id in (select m.user_id from public.family_members m where m.family_id = public.current_family_id()));

-- tabelas novas
create policy families_read on public.families for select to authenticated
  using (id = public.current_family_id());
create policy families_admin_rename on public.families for update to authenticated
  using (id = public.current_family_id() and public.is_family_admin())
  with check (id = public.current_family_id() and public.is_family_admin());
create policy family_members_read on public.family_members for select to authenticated
  using (family_id = public.current_family_id());
create policy family_invites_admin_read on public.family_invites for select to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());

-- ---------------------------------------------------------------------
-- 8. RPCs ajustadas
-- ---------------------------------------------------------------------
create or replace function public.family_goal_add_amount(p_goal_id uuid, p_amount numeric)
returns void language plpgsql security definer set search_path to 'public'
as $function$
begin
  if not public.is_family_user() then raise exception 'Sem acesso à família'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000000 then raise exception 'Valor inválido'; end if;
  update public.family_savings_goals set saved_amount = saved_amount + round(p_amount, 2)
   where id = p_goal_id and family_id = public.current_family_id();
  if not found then raise exception 'Meta não encontrada'; end if;
end
$function$;

create or replace function public.family_set_user_role(p_user_id uuid, p_role text)
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_old_role text;
  v_family uuid := public.current_family_id();
begin
  if auth.uid() is null or v_family is null or not public.is_family_admin() then
    raise exception 'Somente administradores podem alterar permissões';
  end if;
  if p_role not in ('admin','member') then raise exception 'Perfil inválido'; end if;
  perform pg_advisory_xact_lock(7425101);
  select role into v_old_role from public.family_members
   where user_id = p_user_id and family_id = v_family for update;
  if not found then raise exception 'Usuário não encontrado'; end if;
  if v_old_role = 'admin' and p_role = 'member'
     and (select count(*) from public.family_members where family_id = v_family and role = 'admin') <= 1 then
    raise exception 'Não é permitido remover o último administrador';
  end if;
  update public.family_members set role = p_role where user_id = p_user_id and family_id = v_family;
  update public.family_user_profiles set role = p_role where id = p_user_id;  -- o app ainda lê o papel daqui
end
$function$;

-- push: devolve também a família de cada usuário, para o envio filtrar por família
create or replace function public.family_push_snapshot(p_secret text)
returns jsonb language plpgsql security definer set search_path to ''
as $function$
begin
  if not exists (select 1 from public.family_push_config where id = 1 and cron_secret = p_secret) then
    raise exception 'Unauthorized';
  end if;
  return jsonb_build_object(
    'members',  (select coalesce(jsonb_agg(jsonb_build_object('user_id', m.user_id, 'family_id', m.family_id)), '[]'::jsonb) from public.family_members m),
    'subs',     (select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) from public.family_push_subscriptions s),
    'settings', (select coalesce(jsonb_agg(to_jsonb(a)), '[]'::jsonb) from public.family_alert_settings a),
    'bills',    (select coalesce(jsonb_agg(to_jsonb(b)), '[]'::jsonb) from public.scheduled_bills b
                  where b.status is distinct from 'paid' and b.due_date <= current_date + 31),
    'tx',       (select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from public.transactions t
                  where t.kind = 'expense' and t.status is distinct from 'paid' and t.due_date <= current_date + 31),
    'cards',    (select coalesce(jsonb_agg(to_jsonb(c)), '[]'::jsonb) from public.family_card_charges c
                  where c.statement_due >= date_trunc('month', current_date)::date and c.statement_due <= current_date + 31),
    'payments', (select coalesce(jsonb_agg(to_jsonb(p)), '[]'::jsonb) from public.family_card_payments p
                  where p.statement_due >= date_trunc('month', current_date)::date and p.statement_due <= current_date + 31),
    'budgets',  (select coalesce(jsonb_agg(to_jsonb(b)), '[]'::jsonb) from public.family_category_budgets b
                  where b.month = to_char(current_date, 'YYYY-MM'))
  );
end
$function$;

create or replace function public.family_wa_claim_send_test(p_user uuid)
returns boolean language plpgsql security definer set search_path to ''
as $function$
declare count_rows integer;
begin
  if not exists (select 1 from public.family_members where user_id = p_user) then return false; end if;
  insert into public.family_wa_send_test_limiter(user_id, last_requested_at) values (p_user, now())
  on conflict (user_id) do update set last_requested_at = excluded.last_requested_at
   where public.family_wa_send_test_limiter.last_requested_at < now() - interval '90 seconds';
  get diagnostics count_rows = row_count;
  return count_rows = 1;
end
$function$;

-- WhatsApp: grava na família de quem enviou e só aceita conta/pessoa/categoria dessa família
create or replace function public.family_wa_commit(p_user uuid, p_wa text, p_draft uuid)
returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare
  d public.family_wa_drafts%rowtype; s jsonb; k text; pay text; card text; category text; descr text;
  amount numeric; basis text; installment_count integer; installment_start integer; p_date date;
  paid_status text; account uuid; i integer; due_date date; due_base date; closing_day integer; due_day integer;
  piece numeric; total_cents bigint; base_cents bigint; extra bigint; ids uuid[] := '{}'::uuid[]; new_id uuid;
  group_id uuid := gen_random_uuid(); person uuid; person_name text; original_claim text; fam uuid;
begin
  if not exists (select 1 from public.family_wa_links l where l.user_id = p_user and l.wa_id = p_wa) then
    raise exception 'Whatsapp nao vinculado';
  end if;
  select m.family_id into fam from public.family_members m where m.user_id = p_user;
  if fam is null then raise exception 'Usuario sem familia'; end if;
  select * into d from public.family_wa_drafts where id = p_draft and user_id = p_user and wa_id = p_wa for update;
  if not found then raise exception 'Rascunho nao encontrado'; end if;
  if d.status = 'saved' then
    return jsonb_build_object('status','saved','ids',d.result_ids,'kind',d.result_kind);
  end if;
  if d.status <> 'confirming' or d.expires_at < now() then raise exception 'Confirmacao invalida ou vencida'; end if;
  original_claim := current_setting('request.jwt.claim.sub', true);
  perform set_config('request.jwt.claim.sub', p_user::text, true);
  s := d.state; k := s->>'kind'; pay := s->>'method'; card := s->>'card';
  category := trim(coalesce(s->>'category','')); descr := trim(coalesce(s->>'description',''));
  if k not in ('expense','income') or length(descr) < 2 or length(descr) > 250 or length(category) < 2 or length(category) > 60 then
    raise exception 'Dados incompletos';
  end if;
  if not (category = any(array['Supermercado','Alimentação','Moradia','Contas da casa','Transporte','Veículo','Saúde','Educação','Lazer','Assinaturas','Compras','Outros','Salário','Serviços','Reembolso','Investimentos','Receitas diversas'])
          or exists (select 1 from public.family_expense_categories where family_id = fam and lower(name) = lower(category))) then
    raise exception 'Categoria desconhecida';
  end if;
  if s->>'amount' is null or s->>'date' is null or s->>'installments' is null or s->>'person_id' is null then
    raise exception 'Dados incompletos';
  end if;
  person := (s->>'person_id')::uuid;
  select p.display_name into person_name
    from public.family_user_profiles p
    join public.family_members m on m.user_id = p.id and m.family_id = fam
   where p.id = person;
  if not found then raise exception 'Pessoa nao encontrada'; end if;
  amount := (s->>'amount')::numeric; p_date := (s->>'date')::date; installment_count := (s->>'installments')::integer;
  installment_start := coalesce((s->>'installment_start')::integer, 1); basis := coalesce(s->>'amount_basis','each');
  if amount <= 0 or amount > 99999999 or round(amount,2) <> amount then raise exception 'Valor invalido'; end if;
  if installment_count < 1 or installment_count > 120 or installment_start < 1 or installment_start > installment_count then
    raise exception 'Parcelamento invalido';
  end if;
  if basis not in ('each','total') then raise exception 'Valor das parcelas indefinido'; end if;
  if p_date < date '2000-01-01' or p_date > (now() at time zone 'America/Sao_Paulo')::date + 365 then
    raise exception 'Data fora do intervalo';
  end if;
  total_cents := round(amount*100)::bigint; base_cents := total_cents; extra := 0;
  if installment_count > 1 and basis = 'total' then
    base_cents := total_cents / installment_count; extra := total_cents - (base_cents * installment_count);
  end if;
  if base_cents < 1 then raise exception 'Parcela inferior a um centavo'; end if;
  if pay = 'card' then
    if k <> 'expense' or card not in ('nubank','santander') then raise exception 'Cartao nao suportado'; end if;
    if card = 'nubank' then closing_day := 25; due_day := 2; else closing_day := 3; due_day := 10; end if;
    due_base := date_trunc('month', p_date::timestamp)::date;
    if extract(day from p_date) > closing_day then due_base := (due_base + interval '1 month')::date; end if;
    if due_day < closing_day then due_base := (due_base + interval '1 month')::date; end if;
    for i in installment_start..installment_count loop
      piece := (base_cents + case when basis = 'total' and i <= extra then 1 else 0 end) / 100.0;
      due_date := (due_base + ((i - installment_start) * interval '1 month'))::date + (due_day - 1);
      insert into public.family_card_charges(family_id, owner_id, recorded_by, card, description, category_label, amount, purchase_date,
                                             installment_number, installment_total, group_id, statement_due, family_member_id)
      values (fam, p_user, p_user, card, descr, category, piece, p_date, i, installment_count, group_id, due_date, person)
      returning id into new_id;
      ids := array_append(ids, new_id);
    end loop;
  else
    if pay not in ('pix','debito','dinheiro','transferencia','boleto','outros') then raise exception 'Forma de pagamento invalida'; end if;
    if s->>'account_id' is null or s->>'paid_status' is null then raise exception 'Conta ou status ausente'; end if;
    account := (s->>'account_id')::uuid;
    if not exists (select 1 from public.financial_accounts where id = account and family_id = fam) then
      raise exception 'Conta bancaria invalida';
    end if;
    paid_status := s->>'paid_status';
    if paid_status not in ('paid','planned') then raise exception 'Situacao invalida'; end if;
    for i in installment_start..installment_count loop
      piece := (base_cents + case when basis = 'total' and i <= extra then 1 else 0 end) / 100.0;
      due_date := (date_trunc('month', p_date::timestamp)::date + ((i - installment_start) * interval '1 month'))::date;
      due_date := due_date + least(extract(day from p_date)::integer, extract(day from ((due_date + interval '1 month')::date - 1))::integer) - 1;
      insert into public.transactions(family_id, owner_id, account_id, recorded_by, recorded_by_name, description, amount, kind, status,
                                      due_date, paid_at, category_label, payment_method, installment_group, installment_number,
                                      installment_total, family_member_id)
      values (fam, p_user, account, person, person_name,
              case when i = installment_start then descr else descr || ' (' || i || '/' || installment_count || ')' end,
              piece, k,
              case when i = installment_start then paid_status else 'planned' end, due_date,
              case when i = installment_start and paid_status = 'paid' then (p_date::timestamp at time zone 'America/Sao_Paulo') else null end,
              category, pay,
              case when installment_count > 1 then group_id else null end,
              case when installment_count > 1 then i else null end,
              case when installment_count > 1 then installment_count else null end,
              person)
      returning id into new_id;
      ids := array_append(ids, new_id);
    end loop;
  end if;
  perform set_config('request.jwt.claim.sub', coalesce(original_claim, ''), true);
  update public.family_wa_drafts set status = 'saved', result_ids = ids,
         result_kind = case when pay = 'card' then 'card' else k end, updated_at = now()
   where id = d.id;
  return jsonb_build_object('status','saved','ids',ids,'kind',case when pay = 'card' then 'card' else k end);
end
$function$;

-- ---------------------------------------------------------------------
-- 9. Onboarding
-- ---------------------------------------------------------------------
-- Perfil criado no cadastro (o gatilho existia como função, mas não estava ligado)
create or replace function public.family_user_on_signup()
returns trigger language plpgsql security definer set search_path to 'public'
as $function$
begin
  insert into public.family_user_profiles(id, email, display_name, role)
  values (new.id, coalesce(new.email,''),
          coalesce(new.raw_user_meta_data->>'full_name', split_part(coalesce(new.email,''),'@',1)), 'member')
  on conflict (id) do nothing;
  return new;
end
$function$;

drop trigger if exists family_user_on_signup on auth.users;
create trigger family_user_on_signup after insert on auth.users
  for each row execute function public.family_user_on_signup();

-- Quem se cadastra sozinho cria a própria família e vira admin
create or replace function public.family_create(p_name text)
returns uuid language plpgsql security definer set search_path to ''
as $function$
declare v_family uuid;
begin
  if auth.uid() is null then raise exception 'Sessão necessária'; end if;
  if exists (select 1 from public.family_members where user_id = auth.uid()) then
    raise exception 'Você já participa de uma família';
  end if;
  if p_name is null or char_length(btrim(p_name)) not between 2 and 80 then raise exception 'Nome inválido'; end if;
  insert into public.families(name, created_by) values (btrim(p_name), auth.uid()) returning id into v_family;
  insert into public.family_members(family_id, user_id, role) values (v_family, auth.uid(), 'admin');
  insert into public.family_user_profiles(id, email, display_name, role)
  select u.id, coalesce(u.email,''), coalesce(u.raw_user_meta_data->>'full_name', split_part(coalesce(u.email,''),'@',1)), 'admin'
    from auth.users u where u.id = auth.uid()
  on conflict (id) do update set role = 'admin';
  return v_family;
end
$function$;

-- ---------------------------------------------------------------------
-- 10. Permissões
-- ---------------------------------------------------------------------
-- funções de gatilho: ninguém chama direto
revoke execute on function public.family_stamp_actor(), public.family_user_on_signup(),
  public.set_transaction_recorder(), public.family_protect_record_owner(),
  public.assert_own_financial_refs(), public.check_family_child_owner()
  from public, anon, authenticated;
-- funções de acesso e RPCs do app: só usuário logado
revoke execute on function public.current_family_id(), public.is_family_user(), public.is_family_admin(),
  public.family_create(text), public.family_goal_add_amount(uuid, numeric), public.family_set_user_role(uuid, text)
  from public, anon;
grant execute on function public.current_family_id(), public.is_family_user(), public.is_family_admin(),
  public.family_create(text), public.family_goal_add_amount(uuid, numeric), public.family_set_user_role(uuid, text)
  to authenticated;
-- WhatsApp: só o servidor (service_role)
revoke execute on function public.family_wa_commit(uuid, text, uuid), public.family_wa_claim_send_test(uuid)
  from public, anon, authenticated;
-- push (family_push_*): continua com anon + segredo, porque o cron da Vercel chama com a chave pública

-- tabelas novas: escrita só por RPC/servidor
revoke insert, update, delete on public.family_members, public.family_invites from anon, authenticated;
revoke insert, delete on public.families from anon, authenticated;
revoke all on public.families, public.family_members, public.family_invites from anon;

commit;
