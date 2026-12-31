-- COPAF - Abatedouro | Almoxarifado, etapa 1 (31/12/2026)
-- Estoque com valor: compra com itens, saída sempre com destino, contagem física e custo da embalagem no lote.
-- Regras (aceitas em 31/12/2026):
--   · preço = custo médio do mês, sem acréscimo; fica gravado quando o mês fecha
--   · embalagem baixada no lote é custo daquele lote; retirada avulsa é dívida do cooperado
--   · limpeza, EPI e demais materiais entram no rateio pelo consumo; perda e diferença de contagem também
--   · a compra para estoque deixa de entrar no rateio (só o consumo vira custo)
--   · o controle em valor começa em 01/01/2027; a contagem inicial volta como crédito no rateio de dezembro/2026
-- Nada do que existe é apagado: os movimentos anteriores ficam como histórico, só em quantidade.
begin;
create temp table t_antes as select lote_id, custo_lote from v_custo_lote;
create temp table t_rat as select * from v_rateio_mes;
create temp table t_sit as select count(*) n, sum(quantidade) qt from embalagem_movimentos;

-- ───────── 1. Início do controle e cadastro de materiais ─────────
create table almox_config (id smallint primary key default 1 check (id = 1), inicio date not null check (extract(day from inicio) = 1));
insert into almox_config (inicio) values ('2027-01-01');
alter table almox_config enable row level security;
create policy autorizados_ler on almox_config for select to authenticated using (usuario_autorizado());
revoke all on almox_config from anon, authenticated;
grant select on almox_config to authenticated;

create function almox_inicio() returns date language sql stable security definer set search_path = public as $$ select inicio from almox_config $$;
create function usuario_estoque() returns boolean language sql stable security definer set search_path = public as $$ select usuario_caixa() or usuario_admin() $$;
create function almox_mes_fechado(p_data date) returns boolean language sql stable security definer set search_path = public as
$$ select exists (select 1 from competencias where fechada and competencia = date_trunc('month', p_data::timestamp)::date) $$;
revoke execute on function almox_inicio(), usuario_estoque(), almox_mes_fechado(date) from public, anon;
grant execute on function almox_inicio(), usuario_estoque(), almox_mes_fechado(date) to authenticated;

insert into despesa_categorias (nome) values ('Embalagem') on conflict (nome) do nothing;

-- a tabela "embalagens" passa a ser o cadastro de todos os materiais do almoxarifado
alter table embalagens
  add column unidade       text not null default 'un',
  add column cobranca      text not null default 'lote' check (cobranca in ('lote', 'rateio')),   -- lote: embalagem, paga pelo cooperado do lote
  add column categoria_id  bigint references despesa_categorias,
  add column custo_atual   numeric(14,6),
  add column valor_estoque numeric(14,2) not null default 0;
update embalagens set categoria_id = (select id from despesa_categorias where nome = 'Embalagem');
alter table embalagens alter column categoria_id set not null;
revoke insert, update, delete on embalagens from anon, authenticated;
grant insert (nome, estoque_minimo, unidade, cobranca, categoria_id, ativo), update (nome, estoque_minimo, unidade, cobranca, categoria_id, ativo) on embalagens to authenticated;

-- ───────── 2. Movimentos com destino e valor ─────────
create table almox_saidas (
  id             bigint generated always as identity primary key,
  data           date not null,
  destino        text not null check (destino in ('cooperado', 'setor', 'perda')),
  cooperado_id   bigint references cooperados,
  funcionario_id bigint references funcionarios,
  setor          text,
  observacao     text,
  criado_em      timestamptz not null default now(),
  criado_por     text default lower(auth.jwt() ->> 'email'),
  check (destino <> 'cooperado' or cooperado_id is not null),
  check (destino <> 'setor' or funcionario_id is not null or setor is not null),
  check (destino <> 'perda' or observacao is not null)
);
create table almox_contagens (
  id         bigint generated always as identity primary key,
  data       date not null,
  inicial    boolean not null default false,
  itens      jsonb not null,           -- o que foi contado: material, saldo do sistema, contado e preço
  observacao text,
  criado_em  timestamptz not null default now(),
  criado_por text default lower(auth.jwt() ->> 'email')
);
create table almox_excluidos (         -- movimento removido fica registrado
  id           bigint generated always as identity primary key,
  movimento    jsonb not null,
  excluido_em  timestamptz not null default now(),
  excluido_por text default lower(auth.jwt() ->> 'email')
);
alter table almox_saidas enable row level security;
alter table almox_contagens enable row level security;
alter table almox_excluidos enable row level security;
create policy autorizados_ler on almox_saidas for select to authenticated using (usuario_autorizado());
create policy autorizados_ler on almox_contagens for select to authenticated using (usuario_autorizado());
create policy autorizados_ler on almox_excluidos for select to authenticated using (usuario_autorizado());
revoke all on almox_saidas, almox_contagens, almox_excluidos from anon, authenticated;
grant select on almox_saidas, almox_contagens, almox_excluidos to authenticated;

drop view v_embalagem_saldo;
alter table embalagem_movimentos
  alter column quantidade type numeric(12,3),
  add column origem          text check (origem in ('historico', 'saldo_inicial', 'compra', 'lote', 'cooperado', 'setor', 'perda', 'contagem')),
  add column cooperado_id    bigint references cooperados,
  add column despesa_id      bigint references despesas on delete cascade,
  add column saida_id        bigint references almox_saidas,
  add column contagem_id     bigint references almox_contagens,
  add column categoria_id    bigint references despesa_categorias,   -- categoria no momento do lançamento
  add column preco_informado boolean not null default false,         -- compra, saldo inicial ou sobra com preço
  add column custo_unit      numeric(14,6),
  add column valor           numeric(14,2);
update embalagem_movimentos m set origem = case when lote_id is not null then 'lote' else 'historico' end,
  cooperado_id = (select cooperado_id from lotes l where l.id = m.lote_id),
  data = coalesce((select data from lotes l where l.id = m.lote_id), data),
  categoria_id = (select categoria_id from embalagens e where e.id = m.embalagem_id);
alter table embalagem_movimentos alter column origem set not null;
create index on embalagem_movimentos (despesa_id);
create index on embalagem_movimentos (embalagem_id, data);

alter table lotes add column sem_embalagem boolean not null default false;   -- lote que não usou embalagem do estoque

-- prepara o movimento e protege os meses fechados
create function almox_prepara() returns trigger
language plpgsql security definer set search_path = public as $$
declare ini date := almox_inicio(); l lotes;
begin
  if tg_op in ('UPDATE', 'DELETE') and old.data >= ini and old.origem <> 'historico' then
    if almox_mes_fechado(old.data) then raise exception 'O mês % já foi fechado; o estoque dele não pode mais ser alterado.', to_char(old.data, 'MM/YYYY'); end if;
    if old.origem = 'saldo_inicial' and almox_mes_fechado(ini - 1) then raise exception 'O mês % já foi fechado; a contagem inicial não pode mais ser alterada.', to_char(ini - 1, 'MM/YYYY'); end if;
  end if;
  if tg_op = 'DELETE' then
    insert into almox_excluidos (movimento) values (to_jsonb(old));
    return old;
  end if;
  if new.lote_id is not null then
    select * into l from lotes where id = new.lote_id;
    new.tipo := 'saida'; new.origem := 'lote'; new.data := l.data; new.cooperado_id := l.cooperado_id;
  elsif new.origem is null then
    raise exception 'A entrada de material agora é lançada pela compra, no Financeiro, ou pela contagem do estoque.';
  end if;
  if new.data < ini and new.origem not in ('lote', 'historico') then
    raise exception 'O controle do almoxarifado começa em %.', to_char(ini, 'DD/MM/YYYY');
  end if;
  new.categoria_id := (select categoria_id from embalagens where id = new.embalagem_id);
  if new.origem in ('compra', 'saldo_inicial') or (new.origem = 'contagem' and new.tipo = 'entrada' and new.valor is not null) then
    if new.valor is null or new.valor < 0 then raise exception 'Informe o valor do material.'; end if;
    new.preco_informado := true; new.custo_unit := round(new.valor / new.quantidade, 6);
  else
    new.preco_informado := false; new.custo_unit := null; new.valor := null;
  end if;
  if new.data >= ini and almox_mes_fechado(new.data) then raise exception 'O mês % já foi fechado; não aceita movimento de estoque.', to_char(new.data, 'MM/YYYY'); end if;
  if new.origem = 'saldo_inicial' and almox_mes_fechado(ini - 1) then raise exception 'O mês % já foi fechado; a contagem inicial não pode mais ser lançada.', to_char(ini - 1, 'MM/YYYY'); end if;
  return new;
end $$;

-- custo médio do mês: (saldo do início do mês + compras do mês) ÷ quantidade. Mês fechado não é recalculado.
create function almox_recalcular(p_item bigint) returns void
language plpgsql security definer set search_path = public as $$
declare ini date := almox_inicio(); m record; qt numeric := 0; vl numeric := 0; medio numeric; eq numeric; ev numeric; dq numeric; dv numeric;
begin
  perform 1 from embalagens where id = p_item for update;
  for m in select distinct date_trunc('month', data::timestamp)::date as mes from embalagem_movimentos
           where embalagem_id = p_item and data >= ini and origem <> 'historico' order by 1 loop
    if almox_mes_fechado(m.mes) then
      select coalesce((select custo_unit from embalagem_movimentos where embalagem_id = p_item and not preco_informado and custo_unit is not null
                       and origem <> 'historico' and date_trunc('month', data::timestamp)::date = m.mes limit 1), medio) into medio;
    else
      select coalesce(sum(quantidade), 0), coalesce(sum(valor), 0) into eq, ev from embalagem_movimentos
        where embalagem_id = p_item and preco_informado and date_trunc('month', data::timestamp)::date = m.mes and data >= ini;
      if qt > 0 and vl > 0 then medio := (vl + ev) / (qt + eq);
      elsif eq > 0 then medio := ev / eq; vl := qt * medio;       -- saldo zerado ou negativo: vale o preço da compra
      end if;
      update embalagem_movimentos set custo_unit = round(medio, 6), valor = round(quantidade * medio, 2)
        where embalagem_id = p_item and not preco_informado and origem <> 'historico' and data >= ini and date_trunc('month', data::timestamp)::date = m.mes
          and (custo_unit, valor) is distinct from (round(medio, 6), round(quantidade * medio, 2));
    end if;
    select coalesce(sum(case tipo when 'entrada' then quantidade else -quantidade end), 0), coalesce(sum(case tipo when 'entrada' then valor else -valor end), 0)
      into dq, dv from embalagem_movimentos
      where embalagem_id = p_item and origem <> 'historico' and data >= ini and date_trunc('month', data::timestamp)::date = m.mes;
    qt := qt + dq; vl := vl + dv;
    if qt = 0 then vl := 0; end if;
    if medio is null and eq > 0 then medio := ev / eq; end if;
  end loop;
  update embalagens set custo_atual = round(medio, 6), valor_estoque = round(greatest(vl, 0), 2) where id = p_item;
end $$;

create function almox_apos() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op in ('UPDATE', 'DELETE') then perform almox_recalcular(old.embalagem_id); end if;
  if tg_op = 'INSERT' or (tg_op = 'UPDATE' and new.embalagem_id <> old.embalagem_id) then perform almox_recalcular(new.embalagem_id); end if;
  return null;
end $$;
create trigger almox_prepara before insert or delete or update of embalagem_id, tipo, quantidade, data, lote_id, origem on embalagem_movimentos
  for each row execute function almox_prepara();
create trigger almox_apos after insert or delete or update of embalagem_id, tipo, quantidade, data, lote_id, origem on embalagem_movimentos
  for each row execute function almox_apos();
revoke execute on function almox_prepara(), almox_recalcular(bigint), almox_apos() from public, anon, authenticated;

-- lote que muda de cooperado leva junto as embalagens dele
create function lotes_almox() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.cooperado_id <> old.cooperado_id or new.data <> old.data then
    update embalagem_movimentos set data = new.data where lote_id = new.id;
  end if;
  return null;
end $$;
create trigger lotes_almox after update of cooperado_id, data on lotes for each row execute function lotes_almox();
revoke execute on function lotes_almox() from public, anon, authenticated;

-- direto na tabela, só a baixa do lote; o resto passa pelas funções abaixo
drop policy autorizados_all on embalagem_movimentos;
create policy autorizados_ler on embalagem_movimentos for select to authenticated using (usuario_autorizado());
create policy baixa_lote on embalagem_movimentos for insert to authenticated with check (usuario_autorizado() and lote_id is not null);
create policy remove_lote on embalagem_movimentos for delete to authenticated using (usuario_autorizado() and lote_id is not null);
revoke all on embalagem_movimentos from anon, authenticated;
grant select, delete on embalagem_movimentos to authenticated;
grant insert (embalagem_id, tipo, quantidade, data, lote_id, observacao) on embalagem_movimentos to authenticated;

create view v_embalagem_saldo with (security_invoker = true) as
select e.id as embalagem_id, e.nome, e.estoque_minimo, e.ativo,
       coalesce(sum(m.quantidade) filter (where m.tipo = 'entrada'), 0) as entradas,
       coalesce(sum(m.quantidade) filter (where m.tipo = 'saida'), 0)   as saidas,
       coalesce(sum(case m.tipo when 'entrada' then m.quantidade when 'saida' then -m.quantidade end), 0) as saldo,
       e.unidade, e.cobranca, e.categoria_id, e.custo_atual, e.valor_estoque,
       coalesce(bool_or(m.origem = 'saldo_inicial'), false) as contado
from embalagens e
left join embalagem_movimentos m on m.embalagem_id = e.id and m.origem <> 'historico' and m.data >= (select inicio from almox_config)
group by e.id;
grant select on v_embalagem_saldo to authenticated;

-- ───────── 3. Compra para o estoque ─────────
alter table despesas add column estoque boolean not null default false;   -- compra para o almoxarifado: fora do rateio, só o consumo é custo

create function salvar_despesa_itens(p_id bigint, p_d jsonb, p_pag jsonb, p_itens jsonb) returns bigint
language plpgsql security definer set search_path = public as $$
declare v_id bigint; d despesas; tot numeric; x jsonb;
begin
  v_id := salvar_despesa(p_id, p_d, p_pag);      -- confere a permissão e grava despesa e pagamento
  select * into d from despesas where id = v_id;
  delete from embalagem_movimentos where despesa_id = v_id;
  if coalesce(jsonb_array_length(p_itens), 0) = 0 then
    if d.estoque then update despesas set estoque = false where id = v_id; end if;
    return v_id;
  end if;
  if d.data < almox_inicio() then raise exception 'O controle do almoxarifado começa em %. Lance esta compra como despesa comum.', to_char(almox_inicio(), 'DD/MM/YYYY'); end if;
  if d.meses_rateio <> 1 then raise exception 'Compra para o almoxarifado não se rateia em meses: o custo entra conforme o material é usado.'; end if;
  select sum((i ->> 'valor')::numeric) into tot from jsonb_array_elements(p_itens) i;
  if tot is distinct from d.valor then raise exception 'A soma dos itens (%) é diferente do valor da nota (%).', tot, d.valor; end if;
  update despesas set estoque = true where id = v_id;
  for x in select * from jsonb_array_elements(p_itens) loop
    insert into embalagem_movimentos (embalagem_id, tipo, origem, quantidade, valor, data, despesa_id, observacao)
      values ((x ->> 'embalagem_id')::bigint, 'entrada', 'compra', (x ->> 'quantidade')::numeric, (x ->> 'valor')::numeric, d.data, v_id, d.fornecedor);
  end loop;
  return v_id;
end $$;
revoke execute on function salvar_despesa_itens(bigint, jsonb, jsonb, jsonb) from public, anon;
grant execute on function salvar_despesa_itens(bigint, jsonb, jsonb, jsonb) to authenticated;

-- ───────── 4. Saídas com destino ─────────
create function almox_saida(p_data date, p_destino text, p_cooperado bigint, p_funcionario bigint, p_setor text, p_obs text, p_itens jsonb, p_negativo boolean default false) returns bigint
language plpgsql security definer set search_path = public as $$
declare s bigint; x jsonb; sd record;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if coalesce(jsonb_array_length(p_itens), 0) = 0 then raise exception 'Informe o material da saída.'; end if;
  if p_data > (now() at time zone 'America/Fortaleza')::date then raise exception 'A data da saída não pode ser futura.'; end if;
  if p_destino = 'cooperado' and p_cooperado is null then raise exception 'Escolha o cooperado.'; end if;
  if p_destino = 'setor' and p_funcionario is null and coalesce(trim(p_setor), '') = '' then raise exception 'Informe o setor ou o funcionário.'; end if;
  if p_destino = 'perda' and coalesce(trim(p_obs), '') = '' then raise exception 'Informe o motivo da perda.'; end if;
  insert into almox_saidas (data, destino, cooperado_id, funcionario_id, setor, observacao)
    values (p_data, p_destino, case when p_destino = 'cooperado' then p_cooperado end, case when p_destino = 'setor' then p_funcionario end,
            case when p_destino = 'setor' then nullif(trim(p_setor), '') end, nullif(trim(p_obs), '')) returning id into s;
  for x in select * from jsonb_array_elements(p_itens) loop
    insert into embalagem_movimentos (embalagem_id, tipo, origem, quantidade, data, cooperado_id, saida_id, observacao)
      values ((x ->> 'embalagem_id')::bigint, 'saida', p_destino, (x ->> 'quantidade')::numeric, p_data, case when p_destino = 'cooperado' then p_cooperado end, s, nullif(trim(p_obs), ''));
  end loop;
  if not p_negativo then
    select v.nome, v.saldo into sd from v_embalagem_saldo v where v.saldo < 0 and v.embalagem_id in (select (i ->> 'embalagem_id')::bigint from jsonb_array_elements(p_itens) i) limit 1;
    if found then raise exception 'SALDO: a saída deixa "%" com saldo de %.', sd.nome, replace(trim_scale(sd.saldo)::text, '.', ','); end if;
  end if;
  return s;
end $$;
revoke execute on function almox_saida(date, text, bigint, bigint, text, text, jsonb, boolean) from public, anon;
grant execute on function almox_saida(date, text, bigint, bigint, text, text, jsonb, boolean) to authenticated;

create function almox_excluir(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare m embalagem_movimentos;
begin
  if not usuario_estoque() then raise exception 'Só o administrador e os usuários liberados para o caixa removem movimentos do estoque.'; end if;
  select * into m from embalagem_movimentos where id = p_id;
  if not found then raise exception 'Movimento não encontrado.'; end if;
  if m.origem = 'historico' then raise exception 'Movimento anterior ao início do controle: fica só como histórico.'; end if;
  if m.origem = 'compra' then raise exception 'Esta entrada veio de uma compra. Altere ou exclua a despesa, no Financeiro.'; end if;
  delete from embalagem_movimentos where id = p_id;
end $$;
revoke execute on function almox_excluir(bigint) from public, anon;
grant execute on function almox_excluir(bigint) to authenticated;

-- ───────── 5. Contagem física ─────────
-- itens: [{embalagem_id, contado, custo}]. Inicial: grava o saldo do início do controle, com preço. Depois: a diferença vira ajuste no rateio.
create function almox_contagem(p_data date, p_inicial boolean, p_itens jsonb, p_obs text) returns bigint
language plpgsql security definer set search_path = public as $$
declare c bigint; x jsonb; item bigint; sis numeric; dif numeric; custo numeric; e embalagens; reg jsonb := '[]'; ini date := almox_inicio();
begin
  if not usuario_estoque() then raise exception 'Só o administrador e os usuários liberados para o caixa lançam a contagem do estoque.'; end if;
  if p_data < ini then raise exception 'O controle do almoxarifado começa em %.', to_char(ini, 'DD/MM/YYYY'); end if;
  if p_data > (now() at time zone 'America/Fortaleza')::date then raise exception 'A data da contagem não pode ser futura.'; end if;
  if coalesce(jsonb_array_length(p_itens), 0) = 0 then raise exception 'Informe a quantidade contada de pelo menos um material.'; end if;
  insert into almox_contagens (data, inicial, itens, observacao) values (p_data, p_inicial, '[]', nullif(trim(p_obs), '')) returning id into c;
  for x in select * from jsonb_array_elements(p_itens) loop
    item := (x ->> 'embalagem_id')::bigint; custo := (x ->> 'custo')::numeric;
    select * into e from embalagens where id = item;
    if not found then raise exception 'Material não encontrado.'; end if;
    if (x ->> 'contado')::numeric is null or (x ->> 'contado')::numeric < 0 then raise exception 'Informe a quantidade contada de "%".', e.nome; end if;
    select coalesce(sum(case tipo when 'entrada' then quantidade else -quantidade end), 0) into sis from embalagem_movimentos
      where embalagem_id = item and origem <> 'historico' and data between ini and p_data;
    dif := (x ->> 'contado')::numeric - sis;
    if p_inicial then
      if exists (select 1 from embalagem_movimentos where embalagem_id = item and origem = 'saldo_inicial') then raise exception 'A contagem inicial de "%" já foi lançada. Use a contagem comum.', e.nome; end if;
      if dif < 0 then raise exception 'A contagem de "%" é menor que o saldo das compras e saídas já lançadas (%). Confira os lançamentos.', e.nome, replace(trim_scale(sis)::text, '.', ','); end if;
      if dif > 0 then
        if coalesce(custo, 0) <= 0 then raise exception 'Informe o preço unitário de "%".', e.nome; end if;
        insert into embalagem_movimentos (embalagem_id, tipo, origem, quantidade, valor, data, contagem_id) values (item, 'entrada', 'saldo_inicial', dif, round(dif * custo, 2), ini, c);
      end if;
    elsif dif <> 0 then
      if dif > 0 and e.custo_atual is null and coalesce(custo, 0) <= 0 then raise exception 'Informe o preço unitário de "%": ele ainda não tem compra lançada.', e.nome; end if;
      insert into embalagem_movimentos (embalagem_id, tipo, origem, quantidade, valor, data, contagem_id, observacao)
        values (item, case when dif > 0 then 'entrada' else 'saida' end, 'contagem', abs(dif), case when dif > 0 and e.custo_atual is null then round(dif * custo, 2) end, p_data, c, nullif(trim(p_obs), ''));
    end if;
    reg := reg || jsonb_build_object('embalagem_id', item, 'nome', e.nome, 'sistema', sis, 'contado', (x ->> 'contado')::numeric, 'custo', coalesce(custo, e.custo_atual));
  end loop;
  update almox_contagens set itens = reg where id = c;
  return c;
end $$;
revoke execute on function almox_contagem(date, boolean, jsonb, text) from public, anon;
grant execute on function almox_contagem(date, boolean, jsonb, text) to authenticated;

-- ───────── 6. Custo ─────────
-- despesas do mês: sai a compra para estoque, entra o consumo; o saldo inicial volta como crédito no mês anterior ao início
create or replace view v_despesa_mes with (security_invoker = true) as
select d.id as despesa_id, d.categoria_id, k.rateia, d.meses_rateio,
       (d.competencia + make_interval(months => g))::date as competencia,
       round(d.valor / d.meses_rateio, 2)
         + case when g = d.meses_rateio - 1 then d.valor - round(d.valor / d.meses_rateio, 2) * d.meses_rateio else 0 end as valor
from despesas d
join despesa_categorias k on k.id = d.categoria_id
cross join generate_series(0, d.meses_rateio - 1) g
where not d.estoque
union all
select null::bigint, m.categoria_id, k.rateia, 1::smallint, date_trunc('month', m.data::timestamp)::date,
       case m.tipo when 'saida' then coalesce(m.valor, 0) else -coalesce(m.valor, 0) end
from embalagem_movimentos m join despesa_categorias k on k.id = m.categoria_id
where m.origem in ('setor', 'perda', 'contagem')
union all
select null::bigint, m.categoria_id, k.rateia, 1::smallint, (date_trunc('month', m.data::timestamp) - interval '1 month')::date, -m.valor
from embalagem_movimentos m join despesa_categorias k on k.id = m.categoria_id
where m.origem = 'saldo_inicial';

create or replace view v_rateio_mes with (security_invoker = true) as
with meses as (
  select competencia from competencias
  union select date_trunc('month', data::timestamp)::date from lotes
  union select competencia from v_despesa_mes)
select m.competencia, coalesce(c.fechada, false) as fechada,
  coalesce(l.cabecas, 0)   as cabecas,
  coalesce(l.kg_vivo, 0)   as kg_vivo,
  coalesce(l.aves_com_peso, 0) as aves_com_peso,
  coalesce(dd.total, 0)    as diaristas,
  case when c.fechada and c.est_mensalistas is not null then c.est_mensalistas else coalesce(fx.total, 0) end as mensalistas,
  coalesce(dm.total, 0)    as despesas,
  case when c.fechada and c.est_mensalistas is not null then c.est_mensalistas else coalesce(fx.total, 0) end + coalesce(dm.total, 0) as rateio_total,
  round((case when c.fechada and c.est_mensalistas is not null then c.est_mensalistas else coalesce(fx.total, 0) end + coalesce(dm.total, 0))
        / nullif(l.cabecas, 0), 6) as rateio_cabeca,
  coalesce(em.total, 0)    as embalagens          -- embalagem baixada nos lotes: custo direto, fora do rateio
from meses m
left join competencias c on c.competencia = m.competencia
left join lateral (select sum(cabecas_pagantes) cabecas,
                          sum(peso_liquido_kg) filter (where peso_liquido_kg > 0) kg_vivo,
                          sum(cabecas_pagantes) filter (where peso_liquido_kg > 0) aves_com_peso
                   from lotes where date_trunc('month', data::timestamp)::date = m.competencia) l on true
left join lateral (select sum(valor) total from dia_diaristas where date_trunc('month', data::timestamp)::date = m.competencia) dd on true
left join lateral (select sum(valor) total from v_despesa_mes where rateia and competencia = m.competencia) dm on true
left join lateral (select sum(salario_mensal) total from funcionarios where vinculo = 'fixo' and ativo) fx on true
left join lateral (select sum(valor) total from embalagem_movimentos where origem = 'lote' and date_trunc('month', data::timestamp)::date = m.competencia) em on true;

create or replace view v_custo_lote with (security_invoker = true) as
select l.id as lote_id, l.codigo, l.data, l.cooperado_id, l.cabecas_pagantes, l.peso_liquido_kg,
  round(cd.custo_diaristas * l.cabecas_pagantes / nullif(cd.cabecas_dia, 0), 2)  as custo_diaristas,
  round(coalesce(cd.taxa_estrutura, 0) * l.cabecas_pagantes, 2)                    as custo_rateio,
  round(cd.custo_diaristas * l.cabecas_pagantes / nullif(cd.cabecas_dia, 0), 2)
    + round(coalesce(cd.taxa_estrutura, 0) * l.cabecas_pagantes, 2)
    + coalesce(em.total, 0)                                                        as custo_lote,
  round(cd.custo_total / nullif(cd.cabecas_dia, 0) + coalesce(em.total, 0) / nullif(l.cabecas_pagantes, 0), 4) as custo_por_cabeca,
  coalesce(em.total, 0)                                                            as custo_embalagem
from lotes l
join v_custo_dia cd on cd.data = l.data
left join lateral (select sum(m.valor) total from embalagem_movimentos m where m.lote_id = l.id) em on true;

-- ───────── 7. Fechamento do mês ─────────
create or replace function fechar_mes(p_comp date) returns jsonb
language plpgsql set search_path = public as $$
declare v_prox date := (p_comp + interval '1 month')::date; c competencias; n integer; r v_rateio_mes; ultimo bigint; dif numeric; ini date := almox_inicio(); txt text;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  insert into competencias (competencia) values (p_comp) on conflict do nothing;
  select * into c from competencias where competencia = p_comp for update;
  if c.fechada then raise exception 'Este mês já está fechado.'; end if;
  select count(*) into n from dias_producao where competencia = p_comp and not fechado;
  if n > 0 then raise exception 'Há % dia(s) de produção ainda aberto(s) neste mês. Feche-os antes de fechar o mês.', n; end if;
  select count(*) into n from lotes where data >= p_comp and data < v_prox;
  if n = 0 then raise exception 'Não há lotes neste mês.'; end if;

  -- almoxarifado: sem isto o custo da embalagem ficaria incompleto
  if p_comp >= ini then
    if p_comp > ini and not almox_mes_fechado(p_comp - 1) then raise exception 'Feche antes o mês %: o custo médio do estoque passa de um mês para o outro.', to_char(p_comp - 1, 'MM/YYYY'); end if;
    select string_agg(codigo, ', ' order by codigo) into txt from lotes l where data >= p_comp and data < v_prox and not sem_embalagem
      and not exists (select 1 from embalagem_movimentos m where m.lote_id = l.id);
    if txt is not null then raise exception 'Lote(s) sem embalagem lançada: %. Lance as embalagens ou marque que o lote não usou.', txt; end if;
    select string_agg(e.nome, ', ' order by e.nome) into txt from embalagens e where
      (select sum(case tipo when 'entrada' then quantidade else -quantidade end) from embalagem_movimentos m where m.embalagem_id = e.id and m.origem <> 'historico' and m.data >= ini and m.data < v_prox) < 0;
    if txt is not null then raise exception 'Material com saldo negativo no fim do mês: %. Lance a compra ou faça a contagem.', txt; end if;
    select string_agg(distinct e.nome, ', ') into txt from embalagem_movimentos m join embalagens e on e.id = m.embalagem_id where m.origem <> 'historico' and m.data >= p_comp and m.data < v_prox and m.valor is null;
    if txt is not null then raise exception 'Material usado sem preço: %. Lance a compra ou a contagem com o preço.', txt; end if;
  end if;

  -- grava a equipe fixa do fechamento (mudança posterior no cadastro não altera o mês fechado)
  update competencias set est_mensalistas = (select coalesce(sum(salario_mensal), 0) from funcionarios where vinculo = 'fixo' and ativo)
  where competencia = p_comp;
  update competencias set fechada = true where competencia = p_comp;
  select * into r from v_rateio_mes where competencia = p_comp;
  update competencias set est_despesas = r.despesas, est_real = r.rateio_total + r.diaristas + r.embalagens, est_cabecas = r.cabecas,
    est_energia_agua = null, est_arrecadado = null, est_pendente = null
  where competencia = p_comp;

  -- custo final de cada dia e de cada lote
  update dias_producao d set f_diaristas = cd.custo_diaristas, f_cabecas = cd.cabecas_dia, f_estrutura = cd.custo_estrutura, f_total = cd.custo_total
  from v_custo_dia cd where cd.data = d.data and d.competencia = p_comp;
  update lotes l set custo_fechado = cl.custo_lote, custo_cabeca_fechado = round(cl.custo_lote / nullif(l.cabecas_pagantes, 0), 4)
  from v_custo_lote cl where cl.lote_id = l.id and l.data >= p_comp and l.data < v_prox;
  -- centavos do arredondamento ficam no último lote do mês
  select l.id into ultimo from lotes l where l.data >= p_comp and l.data < v_prox order by l.data desc, l.ordem desc limit 1;
  select (r.rateio_total + r.diaristas + r.embalagens) - sum(custo_fechado) into dif from lotes where data >= p_comp and data < v_prox;
  update lotes set custo_fechado = custo_fechado + dif where id = ultimo and abs(dif) < 1;

  return jsonb_build_object('rateio_cabeca', r.rateio_cabeca, 'rateio_total', r.rateio_total, 'diaristas', r.diaristas,
    'mensalistas', r.mensalistas, 'despesas', r.despesas, 'embalagens', r.embalagens, 'cabecas', r.cabecas, 'custo_total', r.rateio_total + r.diaristas + r.embalagens);
end $$;

do $$
declare dif int; difr int; msg text; it bigint; lt bigint;
begin
  select count(*) into dif from t_antes a full join v_custo_lote d using (lote_id) where a.custo_lote is distinct from d.custo_lote;
  select count(*) into difr from t_rat a full join v_rateio_mes d using (competencia) where (a.despesas, a.rateio_total, a.rateio_cabeca) is distinct from (d.despesas, d.rateio_total, d.rateio_cabeca);
  if dif > 0 or difr > 0 then raise exception 'FALHA: % lotes e % meses mudaram', dif, difr; end if;
  if exists (select n::numeric, qt::numeric from t_sit except select count(*)::numeric, sum(quantidade)::numeric from embalagem_movimentos) then raise exception 'FALHA: movimentos mudaram'; end if;
  perform set_config('request.jwt.claims', '{"email":"fariasgilmar438@gmail.com"}', true);
  if not usuario_estoque() then raise exception 'FALHA: Gilmar sem acesso'; end if;
  select id into lt from lotes where data = (select max(data) from lotes where data >= '2026-12-01') limit 1;
  select id into it from embalagens where ativo limit 1;
  insert into embalagem_movimentos (embalagem_id, tipo, quantidade, data, lote_id) values (it, 'saida', 10, current_date, lt);
  select count(*) into dif from t_antes a join v_custo_lote d using (lote_id) where a.custo_lote is distinct from d.custo_lote;
  if dif > 0 then raise exception 'FALHA: baixa de dezembro mexeu no custo'; end if;
  select format('%s materiais, %s movimentos históricos, %s de lotes, %s lotes conferidos, %s meses conferidos', (select count(*) from embalagens), (select count(*) from embalagem_movimentos where origem = 'historico'),
    (select count(*) from embalagem_movimentos where origem = 'lote'), (select count(*) from t_antes), (select count(*) from t_rat)) into msg;
  raise exception 'TESTE OK (desfeito): %', msg;
end $$;
rollback;
