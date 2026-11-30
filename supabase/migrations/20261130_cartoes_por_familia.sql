-- =====================================================================
-- GL Family: cartões de crédito configuráveis por família
-- Data: 2026-11-30
--
-- Antes: Nubank e Santander fixos (check constraints, app e WhatsApp).
-- Agora: tabela family_cards; o campo "card" dos lançamentos guarda o
-- identificador (slug) do cartão da família. Dados atuais não mudam:
-- a Família GL ganha os cartões "nubank" e "santander" com os mesmos dias.
-- =====================================================================

begin;

create table public.family_cards (
  family_id uuid not null default public.current_family_id() references public.families(id) on delete cascade,
  slug text not null check (slug ~ '^[a-z0-9][a-z0-9-]{1,39}$'
                            and slug not in ('pix','debito','dinheiro','transferencia','boleto','outros','card','all')),
  name text not null check (char_length(btrim(name)) between 1 and 60),
  closing_day integer not null check (closing_day between 1 and 28),
  due_day integer not null check (due_day between 1 and 28),
  credit_limit numeric(14,2) not null default 0 check (credit_limit >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (family_id, slug)
);
alter table public.family_cards enable row level security;

-- Cartões atuais da Família GL (mesmos valores que estavam no código)
insert into public.family_cards (family_id, slug, name, closing_day, due_day, credit_limit)
select f.id, c.slug, c.name, c.closing_day, c.due_day, c.credit_limit
from public.families f
cross join (values ('nubank','Nubank',25,2,10750.00), ('santander','Santander',3,10,11680.00))
  as c(slug, name, closing_day, due_day, credit_limit)
where exists (select 1 from public.family_card_charges x where x.family_id = f.id)
   or exists (select 1 from public.family_card_payments x where x.family_id = f.id);

-- Troca a lista fixa por chave estrangeira para os cartões da própria família
alter table public.family_card_charges drop constraint family_card_charges_card_check;
alter table public.family_card_payments drop constraint family_card_payments_card_check;
alter table public.family_card_limit_snapshots drop constraint family_card_limit_snapshots_card_check;

alter table public.family_card_charges add constraint family_card_charges_card_fkey
  foreign key (family_id, card) references public.family_cards(family_id, slug);
alter table public.family_card_payments add constraint family_card_payments_card_fkey
  foreign key (family_id, card) references public.family_cards(family_id, slug);
alter table public.family_card_limit_snapshots add constraint family_card_limit_snapshots_card_fkey
  foreign key (family_id, card) references public.family_cards(family_id, slug);

-- RLS: todos da família leem; só admin cadastra, edita e remove
create policy family_cards_read on public.family_cards for select to authenticated
  using (family_id = public.current_family_id());
create policy family_cards_admin_insert on public.family_cards for insert to authenticated
  with check (family_id = public.current_family_id() and public.is_family_admin());
create policy family_cards_admin_update on public.family_cards for update to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin())
  with check (family_id = public.current_family_id() and public.is_family_admin());
create policy family_cards_admin_delete on public.family_cards for delete to authenticated
  using (family_id = public.current_family_id() and public.is_family_admin());
revoke all on public.family_cards from anon;

-- O identificador do cartão não muda depois de criado (os lançamentos apontam para ele)
create or replace function public.family_cards_protect_slug()
returns trigger language plpgsql set search_path to ''
as $function$
begin
  if new.slug is distinct from old.slug or new.family_id is distinct from old.family_id then
    raise exception 'Não é permitido alterar o identificador do cartão';
  end if;
  return new;
end
$function$;
create trigger family_cards_protect_slug before update on public.family_cards
  for each row execute function public.family_cards_protect_slug();
revoke execute on function public.family_cards_protect_slug() from public, anon, authenticated;

-- Notificações: manda também os nomes dos cartões
create or replace function public.family_push_snapshot(p_secret text)
returns jsonb language plpgsql security definer set search_path to ''
as $function$
begin
  if not exists (select 1 from public.family_push_config where id = 1 and cron_secret = p_secret) then
    raise exception 'Unauthorized';
  end if;
  return jsonb_build_object(
    'members',  (select coalesce(jsonb_agg(jsonb_build_object('user_id', m.user_id, 'family_id', m.family_id)), '[]'::jsonb) from public.family_members m),
    'card_names', (select coalesce(jsonb_agg(jsonb_build_object('family_id', c.family_id, 'slug', c.slug, 'name', c.name)), '[]'::jsonb) from public.family_cards c),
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

-- WhatsApp: fechamento e vencimento vêm do cartão da família
do $$
declare def text;
begin
  select pg_get_functiondef('public.family_wa_commit(uuid,text,uuid)'::regprocedure) into def;
  if position('if k <> ''expense'' or card not in (''nubank'',''santander'') then raise exception ''Cartao nao suportado''; end if;' in def) = 0
     or position('if card = ''nubank'' then closing_day := 25; due_day := 2; else closing_day := 3; due_day := 10; end if;' in def) = 0 then
    raise exception 'family_wa_commit diferente do esperado; ajuste manual necessário';
  end if;
  def := replace(def,
    'if k <> ''expense'' or card not in (''nubank'',''santander'') then raise exception ''Cartao nao suportado''; end if;',
    'if k <> ''expense'' then raise exception ''Cartao nao suportado''; end if;');
  def := replace(def,
    'if card = ''nubank'' then closing_day := 25; due_day := 2; else closing_day := 3; due_day := 10; end if;',
    'select fc.closing_day, fc.due_day into closing_day, due_day from public.family_cards fc where fc.family_id = fam and fc.slug = card and fc.active; if not found then raise exception ''Cartao nao suportado''; end if;');
  execute def;
end $$;

commit;
