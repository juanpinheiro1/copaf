-- Teste da 021 com rollback (09/12/2026)
begin;

-- ───────── 1. Conta "Vales em aberto" e novos tipos de lançamento ─────────
alter table contas_financeiras drop constraint contas_financeiras_tipo_check;
alter table contas_financeiras add constraint contas_financeiras_tipo_check check (tipo in ('caixa', 'banco', 'externa', 'vale'));
insert into contas_financeiras (id, nome, tipo, ordem) values (4, 'Vales em aberto', 'vale', 4);

alter table livro_caixa drop constraint livro_caixa_tipo_check;
alter table livro_caixa add constraint livro_caixa_tipo_check check (tipo in
  ('pagamento', 'recebimento', 'entrada', 'retirada', 'transferencia', 'ajuste', 'abertura', 'estorno', 'vale', 'adiantamento'));

-- ───────── 2. Cadastros: clientes, categorias de receita, preço de venda ─────────
create table clientes (
  id           bigint generated always as identity primary key,
  nome         text not null,
  documento    text,
  telefone     text,
  cidade       text,
  cooperado_id bigint references cooperados,
  ativo        boolean not null default true,
  criado_em    timestamptz not null default now(),
  criado_por   text default lower(auth.jwt() ->> 'email')
);
create unique index on clientes (lower(trim(nome)));
alter table clientes enable row level security;
create policy autorizados_all on clientes for all to authenticated using (usuario_autorizado()) with check (usuario_autorizado());
grant select, insert, update on clientes to authenticated;

create table receita_categorias (
  id    bigint generated always as identity primary key,
  nome  text not null unique,
  ativo boolean not null default true
);
insert into receita_categorias (nome) values ('Venda de produtos'), ('Serviço de abate'), ('Aporte / reforço de caixa'), ('Outras receitas');
alter table receita_categorias enable row level security;
create policy autorizados_all on receita_categorias for all to authenticated using (usuario_autorizado()) with check (usuario_autorizado());
grant select, insert, update on receita_categorias to authenticated;

alter table produtos add column preco_venda_kg numeric(10,2) check (preco_venda_kg >= 0);

-- ───────── 3. Vales ─────────
create table vales (
  id             bigint generated always as identity primary key,
  data           date not null,
  funcionario_id bigint references funcionarios,
  pessoa         text not null,
  finalidade     text not null,
  criado_em      timestamptz not null default now(),
  criado_por     text default lower(auth.jwt() ->> 'email')
);
alter table vales enable row level security;
create policy autorizados_ler on vales for select to authenticated using (usuario_autorizado());
grant select on vales to authenticated;

alter table livro_caixa add column vale_id bigint references vales;
create index on livro_caixa (vale_id);

-- ───────── 4. Receitas, pedidos e repasses ─────────
create table receitas (
  id           bigint generated always as identity primary key,
  data         date not null,
  categoria_id bigint not null references receita_categorias,
  cliente_id   bigint references clientes,
  pessoa       text,
  descricao    text not null,
  valor        numeric(12,2) not null check (valor > 0),
  documento    text,
  criado_em    timestamptz not null default now(),
  criado_por   text default lower(auth.jwt() ->> 'email')
);
alter table receitas enable row level security;
create policy autorizados_ler on receitas for select to authenticated using (usuario_autorizado());
grant select on receitas to authenticated;

create table pedidos (
  id          bigint generated always as identity primary key,
  data        date not null,
  cliente_id  bigint not null references clientes,
  observacao  text,
  valor_total numeric(12,2) not null check (valor_total > 0),
  situacao    text not null default 'ativo' check (situacao in ('ativo', 'cancelado')),
  cancelado_motivo text,
  cancelado_em timestamptz,
  cancelado_por text,
  criado_em   timestamptz not null default now(),
  criado_por  text default lower(auth.jwt() ->> 'email')
);
create table pedido_itens (
  id           bigint generated always as identity primary key,
  pedido_id    bigint not null references pedidos,
  lote_id      bigint not null references lotes,
  cooperado_id bigint not null references cooperados,
  produto      text not null references produtos,
  conservacao  text not null check (conservacao in ('resfriado', 'congelado')),
  peso_kg      numeric(10,2) not null check (peso_kg > 0),
  volumes      integer check (volumes > 0),
  preco_kg     numeric(10,2) not null check (preco_kg >= 0),
  valor        numeric(12,2) not null check (valor >= 0)
);
create index on pedido_itens (pedido_id);
alter table pedidos enable row level security;
alter table pedido_itens enable row level security;
create policy autorizados_ler on pedidos for select to authenticated using (usuario_autorizado());
create policy autorizados_ler on pedido_itens for select to authenticated using (usuario_autorizado());
grant select on pedidos, pedido_itens to authenticated;

alter table expedicoes add column pedido_id bigint references pedidos;
create index on expedicoes (pedido_id);

create table repasses (
  id            bigint generated always as identity primary key,
  cooperado_id  bigint not null references cooperados,
  data          date not null,
  ate_livro_id  bigint not null,            -- recebimentos considerados: até este lançamento do livro
  valor_vendas  numeric(12,2) not null,     -- vendas recebidas do cooperado neste repasse
  descontos     numeric(12,2) not null default 0,
  valor_liquido numeric(12,2) not null,
  observacao    text,
  situacao      text not null default 'ativo' check (situacao in ('ativo', 'cancelado')),
  criado_em     timestamptz not null default now(),
  criado_por    text default lower(auth.jwt() ->> 'email')
);
create table repasse_descontos (
  id         bigint generated always as identity primary key,
  repasse_id bigint not null references repasses,
  descricao  text not null,
  valor      numeric(12,2) not null check (valor > 0)
);
alter table repasses enable row level security;
alter table repasse_descontos enable row level security;
create policy autorizados_ler on repasses for select to authenticated using (usuario_autorizado());
create policy autorizados_ler on repasse_descontos for select to authenticated using (usuario_autorizado());
grant select on repasses, repasse_descontos to authenticated;

-- títulos: novas origens
do $$ declare c record; begin
  for c in select conname from pg_constraint where conrelid = 'titulos'::regclass and contype = 'c' and pg_get_constraintdef(oid) ~ 'origem' loop
    execute format('alter table titulos drop constraint %I', c.conname);
  end loop;
end $$;
alter table titulos add column receita_id bigint references receitas on delete cascade;
alter table titulos add column pedido_id  bigint references pedidos;
alter table titulos add column repasse_id bigint references repasses;
alter table titulos add column cliente_id bigint references clientes;
alter table titulos add column cooperado_id bigint references cooperados;
alter table titulos add constraint titulos_origem_check check (
  (origem = 'despesa' and natureza = 'pagar'   and despesa_id is not null) or
  (origem = 'diaria'  and natureza = 'pagar'   and dia_diarista_id is not null) or
  (origem = 'repasse' and natureza = 'pagar'   and repasse_id is not null) or
  (origem = 'receita' and natureza = 'receber' and receita_id is not null) or
  (origem = 'pedido'  and natureza = 'receber' and pedido_id is not null));
create index on titulos (receita_id);
create index on titulos (pedido_id);
create index on titulos (repasse_id);

-- ───────── 5. Visões ─────────
-- situação de cada vale (estornos contam com sinal contrário, pela natureza do lançamento original)
create view v_vales with (security_invoker = true) as
with m as (
  select l.vale_id, coalesce(o.tipo, l.tipo) as tipo_base, coalesce(o.sentido, l.sentido) as sentido_base,
         case when l.estorno_de is null then l.valor else -l.valor end as v, l.data
  from livro_caixa l left join livro_caixa o on o.id = l.estorno_de
  where l.conta_id = 4 and l.vale_id is not null)
select v.*,
  coalesce(sum(m.v) filter (where m.tipo_base = 'vale' and m.sentido_base = 'C'), 0) as entregue,
  coalesce(sum(m.v) filter (where m.tipo_base = 'pagamento'), 0) as comprovado,
  coalesce(sum(m.v) filter (where m.tipo_base = 'vale' and m.sentido_base = 'D'), 0) as devolvido,
  coalesce(sum(case when m.sentido_base = 'C' then m.v else -m.v end), 0) as saldo,
  max(m.data) as ultimo_movimento,
  case when coalesce(sum(m.v) filter (where m.tipo_base = 'vale' and m.sentido_base = 'C'), 0) <= 0 then 'estornado'
       when coalesce(sum(case when m.sentido_base = 'C' then m.v else -m.v end), 0) > 0 then 'aberto'
       else 'prestado' end as situacao
from vales v left join m on m.vale_id = v.id
group by v.id;
grant select on v_vales to authenticated;

-- cada recebimento de pedido, repartido entre os cooperados donos dos itens (o que fica "a repassar")
create view v_repasse_mov with (security_invoker = true) as
with tot as (select pedido_id, sum(valor) as total from pedido_itens group by pedido_id),
     coop as (select pedido_id, cooperado_id, sum(valor) as parte from pedido_itens group by pedido_id, cooperado_id)
select l.id as livro_id, l.data, l.recibo, t.pedido_id, p.cliente_id, c.cooperado_id,
       round(case when l.sentido = 'C' then l.valor else -l.valor end * c.parte / nullif(tot.total, 0), 2) as valor
from livro_caixa l
join titulos t on t.id = l.titulo_id and t.origem = 'pedido'
join pedidos p on p.id = t.pedido_id
join tot on tot.pedido_id = t.pedido_id
join coop c on c.pedido_id = t.pedido_id;
grant select on v_repasse_mov to authenticated;

create view v_repasse_saldo with (security_invoker = true) as
select co.id as cooperado_id, co.nome,
  coalesce((select sum(valor) from v_repasse_mov m where m.cooperado_id = co.id), 0) as recebido,
  coalesce((select sum(valor_vendas) from repasses r where r.cooperado_id = co.id and r.situacao = 'ativo'), 0) as repassado,
  coalesce((select sum(valor) from v_repasse_mov m where m.cooperado_id = co.id), 0)
    - coalesce((select sum(valor_vendas) from repasses r where r.cooperado_id = co.id and r.situacao = 'ativo'), 0) as a_repassar,
  (select max(data) from repasses r where r.cooperado_id = co.id and r.situacao = 'ativo') as ultimo_repasse
from cooperados co;
grant select on v_repasse_saldo to authenticated;

-- ───────── 6. Regras: contas de vale e externa fora dos lançamentos comuns ─────────
create or replace function pagar_titulos(p_ids bigint[], p_data date, p_conta smallint, p_forma text default null, p_valor numeric default null, p_documento text default null)
returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare t titulos; s numeric; v numeric; r livro_caixa; tp text;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if p_ids is null or cardinality(p_ids) = 0 then raise exception 'Escolha ao menos uma conta.'; end if;
  if p_valor is not null and cardinality(p_ids) > 1 then raise exception 'Pagamento parcial só para uma conta por vez.'; end if;
  select tipo into tp from contas_financeiras where id = p_conta and ativo;
  if tp is null then raise exception 'Escolha a conta (Caixa ou Banco).'; end if;
  if tp = 'vale' then raise exception 'Para pagar com o dinheiro de um vale, use a prestação de contas do vale.'; end if;
  for t in select * from titulos where id = any(p_ids) order by vencimento, id for update loop
    s := t.valor - titulo_pago(t.id);
    if s <= 0 then raise exception 'A conta "%" já está quitada.', t.descricao; end if;
    v := coalesce(p_valor, s);
    if v <= 0 or v > s then raise exception 'O valor de "%" deve ser maior que zero e no máximo %.', t.descricao, s; end if;
    insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, titulo_id, forma_pagamento, documento)
      values (p_data, p_conta, case t.natureza when 'pagar' then 'D' else 'C' end, v,
              case t.natureza when 'pagar' then 'pagamento' else 'recebimento' end,
              t.descricao || case when t.parcelas > 1 then format(' (parcela %s/%s)', t.parcela, t.parcelas) else '' end,
              t.pessoa, t.id, nullif(trim(p_forma), ''), coalesce(nullif(trim(p_documento), ''), t.documento))
      returning * into r;
    return next r;
  end loop;
  if not found then raise exception 'Conta não encontrada.'; end if;
end $$;

-- p_tipo: entrada | retirada | adiantamento | sobra | falta | abertura
drop function lancar_livro(date, smallint, text, numeric, text, text, text, text);
create function lancar_livro(p_data date, p_conta smallint, p_tipo text, p_valor numeric, p_historico text, p_pessoa text default null, p_forma text default null, p_documento text default null)
returns livro_caixa
language plpgsql security definer set search_path = public as $$
declare r livro_caixa;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if p_tipo in ('sobra', 'falta', 'abertura') and not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa lançam ajustes e saldo de abertura.'; end if;
  if p_tipo not in ('entrada', 'retirada', 'adiantamento', 'sobra', 'falta', 'abertura') then raise exception 'Tipo de lançamento inválido.'; end if;
  if p_tipo = 'abertura' and exists (select 1 from livro_caixa where conta_id = p_conta) then raise exception 'Saldo de abertura só no primeiro lançamento da conta.'; end if;
  if (select tipo from contas_financeiras where id = p_conta) not in ('caixa', 'banco') then raise exception 'Lançamento avulso só no Caixa interno ou no Banco.'; end if;
  if coalesce(trim(p_historico), '') = '' then raise exception 'Informe o histórico do lançamento.'; end if;
  if p_tipo = 'adiantamento' and coalesce(trim(p_pessoa), '') = '' then raise exception 'Informe quem recebeu o adiantamento.'; end if;
  if coalesce(p_valor, 0) <= 0 then raise exception 'Informe o valor.'; end if;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, forma_pagamento, documento)
    values (p_data, p_conta, case when p_tipo in ('entrada', 'sobra', 'abertura') then 'C' else 'D' end, p_valor,
            case p_tipo when 'sobra' then 'ajuste' when 'falta' then 'ajuste' else p_tipo end,
            trim(p_historico), nullif(trim(p_pessoa), ''), nullif(trim(p_forma), ''), nullif(trim(p_documento), ''))
    returning * into r;
  return r;
end $$;
revoke execute on function lancar_livro(date, smallint, text, numeric, text, text, text, text) from public, anon;
grant execute on function lancar_livro(date, smallint, text, numeric, text, text, text, text) to authenticated;

create or replace function transferir(p_data date, p_de smallint, p_para smallint, p_valor numeric, p_historico text default null)
returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare a livro_caixa; b livro_caixa; h text;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if p_de = p_para then raise exception 'Escolha contas diferentes.'; end if;
  if exists (select 1 from contas_financeiras where id in (p_de, p_para) and (tipo not in ('caixa', 'banco') or not ativo)) then raise exception 'Transferência só entre Caixa e Banco.'; end if;
  h := coalesce(nullif(trim(p_historico), ''), 'Transferência de ' || (select nome from contas_financeiras where id = p_de) || ' para ' || (select nome from contas_financeiras where id = p_para));
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico) values (p_data, p_de, 'D', p_valor, 'transferencia', h) returning * into a;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, par_id) values (p_data, p_para, 'C', p_valor, 'transferencia', h, a.id) returning * into b;
  return next a; return next b;
end $$;

-- estorno: copia o vale e não deixa o vale ficar negativo
create or replace function estornar_lancamento(p_id bigint, p_motivo text) returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare o livro_caixa; par livro_caixa; r livro_caixa; x livro_caixa;
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa podem estornar lançamentos.'; end if;
  if coalesce(trim(p_motivo), '') = '' then raise exception 'Informe o motivo do estorno.'; end if;
  select * into o from livro_caixa where id = p_id;
  if not found then raise exception 'Lançamento não encontrado.'; end if;
  if o.tipo = 'estorno' then raise exception 'Um estorno não pode ser estornado; faça um novo lançamento.'; end if;
  select * into par from livro_caixa where (o.par_id is not null and id = o.par_id) or par_id = o.id;
  for x in select * from livro_caixa where id in (o.id, par.id) order by id loop
    if exists (select 1 from livro_caixa where estorno_de = x.id) then raise exception 'Este lançamento já foi estornado.'; end if;
    insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, titulo_id, estorno_de, forma_pagamento, documento, vale_id)
      values (hoje_br(), x.conta_id, case x.sentido when 'C' then 'D' else 'C' end, x.valor, 'estorno',
              format('Estorno do recibo nº %s (%s): %s', x.recibo, to_char(x.data, 'DD/MM/YYYY'), trim(p_motivo)),
              x.pessoa, x.titulo_id, x.id, x.forma_pagamento, x.documento, x.vale_id)
      returning * into r;
    return next r;
  end loop;
  if o.vale_id is not null and (select saldo from v_vales where id = o.vale_id) < 0 then
    raise exception 'Este vale já tem despesas comprovadas. Estorne antes os pagamentos das despesas do vale.';
  end if;
end $$;

-- ───────── 7. Vales: abrir, complementar, devolver troco, pagar despesa pelo vale ─────────
create function vale_entregar(p_vale bigint, p_data date, p_conta smallint, p_valor numeric, p_hist text)
returns livro_caixa
language plpgsql security definer set search_path = public as $$
declare v vales; a livro_caixa;
begin
  select * into v from vales where id = p_vale;
  if (select tipo from contas_financeiras where id = p_conta and ativo) not in ('caixa', 'banco') then raise exception 'O vale sai do Caixa interno ou do Banco.'; end if;
  if coalesce(p_valor, 0) <= 0 then raise exception 'Informe o valor do vale.'; end if;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, vale_id)
    values (p_data, p_conta, 'D', p_valor, 'vale', p_hist, v.pessoa, v.id) returning * into a;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, vale_id, par_id)
    values (p_data, 4, 'C', p_valor, 'vale', p_hist, v.pessoa, v.id, a.id);
  return a;
end $$;
revoke execute on function vale_entregar(bigint, date, smallint, numeric, text) from public, anon, authenticated;

create function abrir_vale(p_data date, p_conta smallint, p_funcionario bigint, p_pessoa text, p_finalidade text, p_valor numeric)
returns livro_caixa
language plpgsql security definer set search_path = public as $$
declare v vales; nome text;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  nome := coalesce(nullif(trim(p_pessoa), ''), (select f.nome from funcionarios f where f.id = p_funcionario));
  if nome is null then raise exception 'Informe para quem é o vale.'; end if;
  if coalesce(trim(p_finalidade), '') = '' then raise exception 'Informe a finalidade do vale.'; end if;
  insert into vales (data, funcionario_id, pessoa, finalidade) values (p_data, p_funcionario, nome, trim(p_finalidade)) returning * into v;
  return vale_entregar(v.id, p_data, p_conta, p_valor, format('Vale nº %s: %s', v.id, v.finalidade));
end $$;
revoke execute on function abrir_vale(date, smallint, bigint, text, text, numeric) from public, anon;
grant execute on function abrir_vale(date, smallint, bigint, text, text, numeric) to authenticated;

create function complementar_vale(p_vale bigint, p_data date, p_conta smallint, p_valor numeric)
returns livro_caixa
language plpgsql security definer set search_path = public as $$
declare v v_vales;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  select * into v from v_vales where id = p_vale;
  if not found or v.situacao = 'estornado' then raise exception 'Vale não encontrado.'; end if;
  return vale_entregar(p_vale, p_data, p_conta, p_valor, format('Vale nº %s (complemento): %s', v.id, v.finalidade));
end $$;
revoke execute on function complementar_vale(bigint, date, smallint, numeric) from public, anon;
grant execute on function complementar_vale(bigint, date, smallint, numeric) to authenticated;

-- devolve o troco: sai de "Vales em aberto" e entra no Caixa/Banco. Devolve o lançamento de entrada (para o recibo).
create function devolver_vale(p_vale bigint, p_data date, p_conta smallint, p_valor numeric)
returns livro_caixa
language plpgsql security definer set search_path = public as $$
declare v v_vales; a livro_caixa; b livro_caixa; h text;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  perform pg_advisory_xact_lock(919021, p_vale::int);
  select * into v from v_vales where id = p_vale;
  if not found or v.situacao = 'estornado' then raise exception 'Vale não encontrado.'; end if;
  if (select tipo from contas_financeiras where id = p_conta and ativo) not in ('caixa', 'banco') then raise exception 'O troco volta para o Caixa interno ou para o Banco.'; end if;
  if coalesce(p_valor, 0) <= 0 or p_valor > v.saldo then raise exception 'O troco deve ser maior que zero e no máximo o saldo do vale (%).', v.saldo; end if;
  h := format('Vale nº %s (troco devolvido): %s', v.id, v.finalidade);
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, vale_id)
    values (p_data, 4, 'D', p_valor, 'vale', h, v.pessoa, v.id) returning * into a;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, vale_id, par_id)
    values (p_data, p_conta, 'C', p_valor, 'vale', h, v.pessoa, v.id, a.id) returning * into b;
  return b;
end $$;
revoke execute on function devolver_vale(bigint, date, smallint, numeric) from public, anon;
grant execute on function devolver_vale(bigint, date, smallint, numeric) to authenticated;

-- paga um título (despesa) com o dinheiro do vale
create function pagar_com_vale(p_titulo bigint, p_vale bigint, p_data date)
returns livro_caixa
language plpgsql security definer set search_path = public as $$
declare t titulos; v v_vales; s numeric; r livro_caixa;
begin
  perform pg_advisory_xact_lock(919021, p_vale::int);
  select * into t from titulos where id = p_titulo for update;
  select * into v from v_vales where id = p_vale;
  if not found or v.situacao = 'estornado' then raise exception 'Vale não encontrado.'; end if;
  s := t.valor - titulo_pago(t.id);
  if s > v.saldo then
    raise exception 'O comprovante (%) é maior que o saldo do vale (%). Complemente o vale antes de lançar.', s, v.saldo;
  end if;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, titulo_id, documento, vale_id)
    values (p_data, 4, 'D', s, 'pagamento', format('%s (vale nº %s)', t.descricao, v.id), t.pessoa, t.id, t.documento, v.id)
    returning * into r;
  return r;
end $$;
revoke execute on function pagar_com_vale(bigint, bigint, date) from public, anon, authenticated;

-- ───────── 8. Despesas: novo modo de pagamento "vale" ─────────
-- p_pag: { "modo": "agora" | "prazo" | "vale", ... , "vale": id }
create or replace function salvar_despesa(p_id bigint, p_d jsonb, p_pag jsonb) returns bigint
language plpgsql security definer set search_path = public as $$
declare d despesas; v_id bigint; n int; i int; venc date; parte numeric; resto numeric; pago numeric; tid bigint;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if p_id is not null and not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa alteram despesas.'; end if;
  if coalesce((p_d ->> 'valor')::numeric, 0) <= 0 then raise exception 'Informe o valor da despesa.'; end if;

  if p_id is null then
    insert into despesas (data, competencia, meses_rateio, categoria_id, descricao, fornecedor, valor, forma_pagamento, documento, comprovante_path)
    values ((p_d ->> 'data')::date, (p_d ->> 'competencia')::date, coalesce((p_d ->> 'meses_rateio')::smallint, 1), (p_d ->> 'categoria_id')::bigint,
            trim(p_d ->> 'descricao'), nullif(trim(p_d ->> 'fornecedor'), ''), (p_d ->> 'valor')::numeric,
            nullif(p_d ->> 'forma_pagamento', ''), nullif(trim(p_d ->> 'documento'), ''), nullif(p_d ->> 'comprovante_path', ''))
    returning id into v_id;
    pago := 0;
  else
    v_id := p_id;
    select coalesce(sum(titulo_pago(id)), 0) into pago from titulos where despesa_id = v_id;
    select * into d from despesas where id = v_id;
    if not found then raise exception 'Despesa não encontrada.'; end if;
    if pago > 0 and (p_d ->> 'valor')::numeric <> d.valor then
      raise exception 'Esta despesa já tem pagamento registrado. Para mudar o valor, estorne o pagamento no Livro Caixa.';
    end if;
    update despesas set data = (p_d ->> 'data')::date, competencia = (p_d ->> 'competencia')::date,
      meses_rateio = coalesce((p_d ->> 'meses_rateio')::smallint, 1), categoria_id = (p_d ->> 'categoria_id')::bigint,
      descricao = trim(p_d ->> 'descricao'), fornecedor = nullif(trim(p_d ->> 'fornecedor'), ''), valor = (p_d ->> 'valor')::numeric,
      forma_pagamento = nullif(p_d ->> 'forma_pagamento', ''), documento = nullif(trim(p_d ->> 'documento'), ''),
      comprovante_path = nullif(p_d ->> 'comprovante_path', '')
    where id = v_id;
    if pago > 0 then
      update titulos set pessoa = nullif(trim(p_d ->> 'fornecedor'), ''), descricao = trim(p_d ->> 'descricao'), documento = nullif(trim(p_d ->> 'documento'), '')
      where despesa_id = v_id;
      return v_id;
    end if;
    perform desvincular_livro(array(select id from titulos where despesa_id = v_id));
    delete from titulos where despesa_id = v_id;
  end if;

  select * into d from despesas where id = v_id;
  if p_pag ->> 'modo' in ('agora', 'vale') then
    insert into titulos (natureza, origem, despesa_id, pessoa, descricao, documento, emissao, vencimento, valor)
      values ('pagar', 'despesa', v_id, d.fornecedor, d.descricao, d.documento, d.data, coalesce((p_pag ->> 'data_pagamento')::date, d.data), d.valor)
      returning id into tid;
    if p_pag ->> 'modo' = 'vale' then
      perform pagar_com_vale(tid, (p_pag ->> 'vale')::bigint, coalesce((p_pag ->> 'data_pagamento')::date, d.data));
    else
      perform pagar_titulos(array[tid], coalesce((p_pag ->> 'data_pagamento')::date, d.data), (p_pag ->> 'conta')::smallint,
                            coalesce(p_pag ->> 'forma', d.forma_pagamento), null, d.documento);
    end if;
  elsif p_pag ->> 'modo' = 'prazo' then
    n := greatest(coalesce((p_pag ->> 'parcelas')::int, 1), 1);
    if n > 36 then raise exception 'No máximo 36 parcelas.'; end if;
    venc := coalesce((p_pag ->> 'vencimento')::date, d.data);
    parte := round(d.valor / n, 2); resto := d.valor;
    for i in 1..n loop
      insert into titulos (natureza, origem, despesa_id, pessoa, descricao, documento, emissao, vencimento, parcela, parcelas, valor)
        values ('pagar', 'despesa', v_id, d.fornecedor, d.descricao, d.documento, d.data, (venc + make_interval(months => i - 1))::date, i, n,
                case when i = n then resto else parte end);
      resto := resto - parte;
    end loop;
  else
    raise exception 'Escolha se a despesa foi paga agora, pelo vale ou fica a prazo.';
  end if;
  return v_id;
end $$;

-- ───────── 9. Receitas avulsas ─────────
-- gera os títulos a receber (agora = recebido na hora; prazo = parcelas)
create function gerar_titulos_receber(p_origem text, p_ref bigint, p_cliente bigint, p_pessoa text, p_desc text, p_doc text,
                                      p_data date, p_valor numeric, p_pag jsonb) returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare n int; i int; venc date; parte numeric; resto numeric; tid bigint;
begin
  if p_pag ->> 'modo' = 'agora' then
    insert into titulos (natureza, origem, receita_id, pedido_id, cliente_id, pessoa, descricao, documento, emissao, vencimento, valor)
      values ('receber', p_origem, case when p_origem = 'receita' then p_ref end, case when p_origem = 'pedido' then p_ref end,
              p_cliente, p_pessoa, p_desc, p_doc, p_data, coalesce((p_pag ->> 'data_pagamento')::date, p_data), p_valor)
      returning id into tid;
    return query select * from pagar_titulos(array[tid], coalesce((p_pag ->> 'data_pagamento')::date, p_data), (p_pag ->> 'conta')::smallint, p_pag ->> 'forma', null, p_doc);
  elsif p_pag ->> 'modo' = 'prazo' then
    n := greatest(coalesce((p_pag ->> 'parcelas')::int, 1), 1);
    if n > 36 then raise exception 'No máximo 36 parcelas.'; end if;
    venc := coalesce((p_pag ->> 'vencimento')::date, p_data);
    parte := round(p_valor / n, 2); resto := p_valor;
    for i in 1..n loop
      insert into titulos (natureza, origem, receita_id, pedido_id, cliente_id, pessoa, descricao, documento, emissao, vencimento, parcela, parcelas, valor)
        values ('receber', p_origem, case when p_origem = 'receita' then p_ref end, case when p_origem = 'pedido' then p_ref end,
                p_cliente, p_pessoa, p_desc, p_doc, p_data, (venc + make_interval(months => i - 1))::date, i, n, case when i = n then resto else parte end);
      resto := resto - parte;
    end loop;
  else
    raise exception 'Escolha se foi recebido agora ou fica a prazo.';
  end if;
end $$;
revoke execute on function gerar_titulos_receber(text, bigint, bigint, text, text, text, date, numeric, jsonb) from public, anon, authenticated;

-- p_d: data, categoria_id, cliente_id, pessoa, descricao, valor, documento. Devolve os lançamentos (recibo) quando recebida agora.
create function salvar_receita(p_d jsonb, p_pag jsonb) returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare r receitas; quem text;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if coalesce((p_d ->> 'valor')::numeric, 0) <= 0 then raise exception 'Informe o valor da receita.'; end if;
  if coalesce(trim(p_d ->> 'descricao'), '') = '' then raise exception 'Informe a descrição da receita.'; end if;
  quem := coalesce((select nome from clientes where id = (p_d ->> 'cliente_id')::bigint), nullif(trim(p_d ->> 'pessoa'), ''));
  insert into receitas (data, categoria_id, cliente_id, pessoa, descricao, valor, documento)
    values ((p_d ->> 'data')::date, (p_d ->> 'categoria_id')::bigint, (p_d ->> 'cliente_id')::bigint, quem, trim(p_d ->> 'descricao'),
            (p_d ->> 'valor')::numeric, nullif(trim(p_d ->> 'documento'), ''))
    returning * into r;
  return query select * from gerar_titulos_receber('receita', r.id, r.cliente_id, quem, r.descricao, r.documento, r.data, r.valor, p_pag);
end $$;
revoke execute on function salvar_receita(jsonb, jsonb) from public, anon;
grant execute on function salvar_receita(jsonb, jsonb) to authenticated;

create function excluir_receita(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa excluem receitas.'; end if;
  if (select coalesce(sum(titulo_pago(id)), 0) from titulos where receita_id = p_id) > 0 then
    raise exception 'Esta receita tem recebimento no Livro Caixa. Estorne o recebimento antes de excluir.';
  end if;
  perform desvincular_livro(array(select id from titulos where receita_id = p_id));
  delete from receitas where id = p_id;
end $$;
revoke execute on function excluir_receita(bigint) from public, anon;
grant execute on function excluir_receita(bigint) to authenticated;

-- ───────── 10. Pedidos de venda ─────────
-- p_d: data, cliente_id, observacao, itens: [{lote_id, produto, conservacao, peso_kg, volumes, preco_kg}]
create function salvar_pedido(p_d jsonb, p_pag jsonb) returns bigint
language plpgsql security definer set search_path = public as $$
declare p pedidos; it record; cli clientes; tot numeric; c record; e bigint; s numeric;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  select * into cli from clientes where id = (p_d ->> 'cliente_id')::bigint;
  if not found then raise exception 'Escolha o cliente.'; end if;
  if jsonb_array_length(coalesce(p_d -> 'itens', '[]')) = 0 then raise exception 'Inclua ao menos um item no pedido.'; end if;
  perform pg_advisory_xact_lock(919008);   -- mesma câmara: um pedido por vez

  drop table if exists _it;
  create temp table _it on commit drop as
    select (x ->> 'lote_id')::bigint lote_id, x ->> 'produto' produto, x ->> 'conservacao' conservacao,
           round((x ->> 'peso_kg')::numeric, 2) peso_kg, nullif(x ->> 'volumes', '')::int volumes, round((x ->> 'preco_kg')::numeric, 2) preco_kg
    from jsonb_array_elements(p_d -> 'itens') x;
  if exists (select 1 from _it where coalesce(peso_kg, 0) <= 0 or coalesce(preco_kg, -1) < 0) then raise exception 'Confira peso e preço de todos os itens.'; end if;
  for it in select lote_id, produto, conservacao, sum(peso_kg) kg from _it group by 1, 2, 3 loop
    select saldo_kg into s from v_camara_saldo where lote_id = it.lote_id and produto = it.produto and conservacao = it.conservacao;
    if s is null or it.kg > s + 0.005 then
      raise exception 'Saldo insuficiente na câmara para % (lote %): disponível % kg.',
        (select nome from produtos where codigo = it.produto), (select codigo from lotes where id = it.lote_id), coalesce(s, 0);
    end if;
  end loop;
  select sum(round(peso_kg * preco_kg, 2)) into tot from _it;
  if coalesce(tot, 0) <= 0 then raise exception 'O pedido precisa ter valor.'; end if;

  insert into pedidos (data, cliente_id, observacao, valor_total) values ((p_d ->> 'data')::date, cli.id, nullif(trim(p_d ->> 'observacao'), ''), tot) returning * into p;
  insert into pedido_itens (pedido_id, lote_id, cooperado_id, produto, conservacao, peso_kg, volumes, preco_kg, valor)
    select p.id, i.lote_id, l.cooperado_id, i.produto, i.conservacao, i.peso_kg, i.volumes, i.preco_kg, round(i.peso_kg * i.preco_kg, 2)
    from _it i join lotes l on l.id = i.lote_id;
  -- baixa na câmara: uma retirada por cooperado, ligada ao pedido
  for c in select distinct cooperado_id from pedido_itens where pedido_id = p.id loop
    insert into expedicoes (cooperado_id, data, retirado_por, documento, observacao, pedido_id)
      values (c.cooperado_id, p.data, cli.nome, 'Pedido de venda nº ' || p.id, 'Venda ao cliente ' || cli.nome, p.id) returning id into e;
    insert into expedicao_itens (expedicao_id, lote_id, produto, conservacao, peso_kg, volumes)
      select e, lote_id, produto, conservacao, peso_kg, volumes from pedido_itens where pedido_id = p.id and cooperado_id = c.cooperado_id;
  end loop;
  perform gerar_titulos_receber('pedido', p.id, cli.id, cli.nome, 'Pedido de venda nº ' || p.id, null, p.data, tot, p_pag);
  return p.id;
end $$;
revoke execute on function salvar_pedido(jsonb, jsonb) from public, anon;
grant execute on function salvar_pedido(jsonb, jsonb) to authenticated;


-- retirada pela tela da câmara não pode apagar a baixa de um pedido
create function expedicoes_pedido_trava() returns trigger language plpgsql set search_path = public as $$
begin
  if old.pedido_id is not null and (select situacao from pedidos where id = old.pedido_id) = 'ativo' then
    raise exception 'Esta retirada é de um pedido de venda (nº %). Cancele o pedido no Financeiro.', old.pedido_id;
  end if;
  return old;
end $$;
create trigger expedicoes_pedido_trava before delete on expedicoes for each row execute function expedicoes_pedido_trava();

create function cancelar_pedido(p_id bigint, p_motivo text) returns void
language plpgsql security definer set search_path = public as $$
declare p pedidos;
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa cancelam pedidos.'; end if;
  if coalesce(trim(p_motivo), '') = '' then raise exception 'Informe o motivo do cancelamento.'; end if;
  select * into p from pedidos where id = p_id for update;
  if not found or p.situacao = 'cancelado' then raise exception 'Pedido não encontrado ou já cancelado.'; end if;
  if (select coalesce(sum(titulo_pago(id)), 0) from titulos where pedido_id = p_id) > 0 then
    raise exception 'Este pedido tem recebimento no Livro Caixa. Estorne o recebimento antes de cancelar.';
  end if;
  update pedidos set situacao = 'cancelado', cancelado_motivo = trim(p_motivo), cancelado_em = now(), cancelado_por = lower(auth.jwt() ->> 'email') where id = p_id;
  perform desvincular_livro(array(select id from titulos where pedido_id = p_id));
  delete from titulos where pedido_id = p_id;
  delete from expedicoes where pedido_id = p_id;   -- os produtos voltam para a câmara
end $$;

revoke execute on function cancelar_pedido(bigint, text) from public, anon;
grant execute on function cancelar_pedido(bigint, text) to authenticated;

-- ───────── 11. Repasses ─────────
-- p_descontos: [{descricao, valor}]
create function gerar_repasse(p_cooperado bigint, p_data date, p_vencimento date, p_descontos jsonb, p_obs text) returns bigint
language plpgsql security definer set search_path = public as $$
declare s v_repasse_saldo; desc_tot numeric; r repasses; ate bigint;
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa geram repasses.'; end if;
  perform pg_advisory_xact_lock(919022, p_cooperado::int);
  select * into s from v_repasse_saldo where cooperado_id = p_cooperado;
  if not found or s.a_repassar <= 0 then raise exception 'Não há vendas recebidas a repassar para este cooperado.'; end if;
  select coalesce(sum((x ->> 'valor')::numeric), 0) into desc_tot from jsonb_array_elements(coalesce(p_descontos, '[]')) x;
  if exists (select 1 from jsonb_array_elements(coalesce(p_descontos, '[]')) x where coalesce((x ->> 'valor')::numeric, 0) <= 0 or coalesce(trim(x ->> 'descricao'), '') = '') then
    raise exception 'Cada desconto precisa de descrição e valor.';
  end if;
  if desc_tot > s.a_repassar then raise exception 'Os descontos (%) passam do valor a repassar (%).', desc_tot, s.a_repassar; end if;
  select coalesce(max(livro_id), 0) into ate from v_repasse_mov where cooperado_id = p_cooperado;
  insert into repasses (cooperado_id, data, ate_livro_id, valor_vendas, descontos, valor_liquido, observacao)
    values (p_cooperado, p_data, ate, s.a_repassar, desc_tot, s.a_repassar - desc_tot, nullif(trim(p_obs), '')) returning * into r;
  insert into repasse_descontos (repasse_id, descricao, valor)
    select r.id, trim(x ->> 'descricao'), (x ->> 'valor')::numeric from jsonb_array_elements(coalesce(p_descontos, '[]')) x;
  if r.valor_liquido > 0 then
    insert into titulos (natureza, origem, repasse_id, cooperado_id, pessoa, descricao, emissao, vencimento, valor)
      values ('pagar', 'repasse', r.id, p_cooperado, s.nome, format('Repasse nº %s de vendas ao cooperado', r.id), p_data, coalesce(p_vencimento, p_data), r.valor_liquido);
  end if;
  return r.id;
end $$;
revoke execute on function gerar_repasse(bigint, date, date, jsonb, text) from public, anon;
grant execute on function gerar_repasse(bigint, date, date, jsonb, text) to authenticated;

create function cancelar_repasse(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa cancelam repasses.'; end if;
  if (select coalesce(sum(titulo_pago(id)), 0) from titulos where repasse_id = p_id) > 0 then
    raise exception 'Este repasse já tem pagamento no Livro Caixa. Estorne o pagamento antes de cancelar.';
  end if;
  if exists (select 1 from repasses r where r.id = p_id and exists (select 1 from repasses n where n.cooperado_id = r.cooperado_id and n.situacao = 'ativo' and n.id > r.id)) then
    raise exception 'Cancele antes os repasses mais novos deste cooperado.';
  end if;
  perform desvincular_livro(array(select id from titulos where repasse_id = p_id));
  delete from titulos where repasse_id = p_id;
  update repasses set situacao = 'cancelado' where id = p_id and situacao = 'ativo';
  if not found then raise exception 'Repasse não encontrado ou já cancelado.'; end if;
end $$;
revoke execute on function cancelar_repasse(bigint) from public, anon;
grant execute on function cancelar_repasse(bigint) to authenticated;


-- ───── testes ─────
select set_config('request.jwt.claims', '{"email":"fariasgilmar438@gmail.com"}', true);
do $$
declare h date := hoje_br(); msg text := ''; ok boolean; c0 numeric; vid bigint; r livro_caixa; did bigint; did2 bigint; cli bigint; tid bigint; pid bigint; cs record; k0 numeric; rp bigint; n int; rr livro_caixa;
begin
  c0 := saldo_conta(1::smallint, h);
  if (select count(*) from contas_financeiras) <> 4 or (select count(*) from receita_categorias) <> 4 then raise exception 'falha 1'; end if;

  -- 2) vale: abrir 300, despesa 120, despesa maior que o saldo bloqueia, complemento 100, despesa 250, troco 30
  select * into r from abrir_vale(h, 1::smallint, null, 'TESTE PESSOA', 'compras de teste', 300);
  vid := r.vale_id;
  if r.sentido <> 'D' or r.tipo <> 'vale' or saldo_conta(1::smallint, h) <> c0 - 300 or (select saldo from v_vales where id = vid) <> 300 then raise exception 'falha 2a'; end if;
  did := salvar_despesa(null, jsonb_build_object('data', h, 'competencia', date_trunc('month', h)::date, 'categoria_id', (select min(id) from despesa_categorias), 'descricao', 'TESTE nota 1', 'valor', 120),
                        jsonb_build_object('modo', 'vale', 'vale', vid, 'data_pagamento', h));
  if (select saldo from v_vales where id = vid) <> 180 or (select comprovado from v_vales where id = vid) <> 120 or saldo_conta(1::smallint, h) <> c0 - 300 then raise exception 'falha 2b'; end if;
  if (select situacao from v_titulos where despesa_id = did) <> 'pago' then raise exception 'falha 2c'; end if;
  ok := false; begin perform salvar_despesa(null, jsonb_build_object('data', h, 'competencia', date_trunc('month', h)::date, 'categoria_id', (select min(id) from despesa_categorias), 'descricao', 'TESTE nota grande', 'valor', 250),
                        jsonb_build_object('modo', 'vale', 'vale', vid, 'data_pagamento', h)); exception when others then ok := true; end;
  if not ok then raise exception 'falha 2d'; end if;
  perform complementar_vale(vid, h, 1::smallint, 100);
  did2 := salvar_despesa(null, jsonb_build_object('data', h, 'competencia', date_trunc('month', h)::date, 'categoria_id', (select min(id) from despesa_categorias), 'descricao', 'TESTE nota 2', 'valor', 250),
                        jsonb_build_object('modo', 'vale', 'vale', vid, 'data_pagamento', h));
  if (select saldo from v_vales where id = vid) <> 30 then raise exception 'falha 2e'; end if;
  ok := false; begin perform devolver_vale(vid, h, 1::smallint, 31); exception when others then ok := true; end; if not ok then raise exception 'falha 2f'; end if;
  select * into rr from devolver_vale(vid, h, 1::smallint, 30);
  if rr.conta_id <> 1 or rr.sentido <> 'C' or (select situacao from v_vales where id = vid) <> 'prestado' or saldo_conta(1::smallint, h) <> c0 - 370 then raise exception 'falha 2g'; end if;
  -- estornar a abertura com despesas no vale: bloqueado
  ok := false; begin perform estornar_lancamento(r.id, 'teste'); exception when others then ok := true; end; if not ok then raise exception 'falha 2h'; end if;
  -- estornar o pagamento da nota 2: vale volta a ter saldo e a despesa fica em aberto
  perform estornar_lancamento((select id from livro_caixa where titulo_id = (select id from titulos where despesa_id = did2) and estorno_de is null), 'teste');
  if (select saldo from v_vales where id = vid) <> 250 or (select situacao from v_titulos where despesa_id = did2) = 'pago' then raise exception 'falha 2i'; end if;
  msg := msg || 'vale ok; ';

  -- 3) adiantamento
  select * into rr from lancar_livro(h, 1::smallint, 'adiantamento', 50, 'Adiantamento salarial', 'TESTE PESSOA');
  if rr.tipo <> 'adiantamento' or rr.sentido <> 'D' then raise exception 'falha 3a'; end if;
  ok := false; begin perform lancar_livro(h, 1::smallint, 'adiantamento', 50, 'sem pessoa'); exception when others then ok := true; end; if not ok then raise exception 'falha 3b'; end if;
  ok := false; begin perform pagar_titulos(array[(select id from titulos where despesa_id = did2)], h, 4::smallint); exception when others then ok := true; end; if not ok then raise exception 'falha 3c'; end if;
  ok := false; begin perform transferir(h, 1::smallint, 4::smallint, 10); exception when others then ok := true; end; if not ok then raise exception 'falha 3d'; end if;
  msg := msg || 'adiantamento ok; ';

  -- 4) receitas
  insert into clientes (nome) values ('TESTE CLIENTE') returning id into cli;
  c0 := saldo_conta(1::smallint, h);
  select count(*) into n from salvar_receita(jsonb_build_object('data', h, 'categoria_id', (select id from receita_categorias where nome = 'Serviço de abate'), 'cliente_id', cli, 'descricao', 'TESTE abate', 'valor', 500),
                                            jsonb_build_object('modo', 'agora', 'conta', 1, 'forma', 'Dinheiro'));
  if n <> 1 or saldo_conta(1::smallint, h) <> c0 + 500 then raise exception 'falha 4a'; end if;
  perform salvar_receita(jsonb_build_object('data', h, 'categoria_id', (select id from receita_categorias where nome = 'Outras receitas'), 'pessoa', 'Avulso', 'descricao', 'TESTE prazo', 'valor', 100),
                         jsonb_build_object('modo', 'prazo', 'vencimento', h + 10, 'parcelas', 2));
  if (select count(*) from v_titulos where descricao = 'TESTE prazo' and natureza = 'receber' and situacao = 'aberto') <> 2 then raise exception 'falha 4b'; end if;
  select * into rr from pagar_titulos(array[(select min(id) from titulos where descricao = 'TESTE prazo')], h, 2::smallint, 'Pix');
  if rr.sentido <> 'C' or rr.tipo <> 'recebimento' or rr.valor <> 50 then raise exception 'falha 4c'; end if;
  msg := msg || 'receitas ok; ';

  -- 5) pedido: baixa a câmara, recebimento parcial vira "a repassar", repasse com desconto, cancelamentos
  select * into cs from v_camara_saldo where saldo_kg > 20 order by data_abate desc limit 1;
  if cs is null then raise exception 'falha 5: sem saldo na câmara para testar'; end if;
  k0 := cs.saldo_kg;
  pid := salvar_pedido(jsonb_build_object('data', h, 'cliente_id', cli, 'itens', jsonb_build_array(jsonb_build_object('lote_id', cs.lote_id, 'produto', cs.produto, 'conservacao', cs.conservacao, 'peso_kg', 10, 'preco_kg', 12))),
                       jsonb_build_object('modo', 'prazo', 'vencimento', h + 7, 'parcelas', 1));
  if (select valor_total from pedidos where id = pid) <> 120 then raise exception 'falha 5a'; end if;
  if (select saldo_kg from v_camara_saldo where lote_id = cs.lote_id and produto = cs.produto and conservacao = cs.conservacao) <> k0 - 10 then raise exception 'falha 5b'; end if;
  ok := false; begin perform salvar_pedido(jsonb_build_object('data', h, 'cliente_id', cli, 'itens', jsonb_build_array(jsonb_build_object('lote_id', cs.lote_id, 'produto', cs.produto, 'conservacao', cs.conservacao, 'peso_kg', k0, 'preco_kg', 1))),
                       jsonb_build_object('modo', 'prazo')); exception when others then ok := true; end; if not ok then raise exception 'falha 5c'; end if;
  ok := false; begin delete from expedicoes where pedido_id = pid; exception when others then ok := true; end; if not ok then raise exception 'falha 5d'; end if;
  tid := (select id from titulos where pedido_id = pid);
  select * into rr from pagar_titulos(array[tid], h, 1::smallint, 'Dinheiro', 60);
  if (select a_repassar from v_repasse_saldo where cooperado_id = cs.cooperado_id) < 60 then raise exception 'falha 5e'; end if;
  ok := false; begin perform cancelar_pedido(pid, 'teste'); exception when others then ok := true; end; if not ok then raise exception 'falha 5f'; end if;
  n := (select count(*) from repasses);
  rp := gerar_repasse(cs.cooperado_id, h, h + 5, jsonb_build_array(jsonb_build_object('descricao', 'Serviço de abate', 'valor', 10)), 'teste');
  if (select a_repassar from v_repasse_saldo where cooperado_id = cs.cooperado_id) <> 0 then raise exception 'falha 5g'; end if;
  if (select valor_liquido from repasses where id = rp) <> (select valor_vendas from repasses where id = rp) - 10 or (select natureza from titulos where repasse_id = rp) <> 'pagar' then raise exception 'falha 5h'; end if;
  perform cancelar_repasse(rp);
  perform estornar_lancamento(rr.id, 'teste');
  perform cancelar_pedido(pid, 'teste');
  if (select saldo_kg from v_camara_saldo where lote_id = cs.lote_id and produto = cs.produto and conservacao = cs.conservacao) <> k0 then raise exception 'falha 5i'; end if;
  msg := msg || format('pedido ok (câmara %s kg); ', k0);

  -- 6) quem não é liberado
  perform set_config('request.jwt.claims', '{"email":"juanpinheiro1@gmail.com"}', true);
  ok := false; begin perform cancelar_repasse(rp); exception when others then ok := true; end; if not ok then raise exception 'falha 6'; end if;

  raise exception 'TESTE OK (desfeito): %', msg;
end $$;
