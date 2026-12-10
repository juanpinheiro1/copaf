-- Teste da 019 com rollback (09/12/2026)
begin;

-- ───────── 0. Sai o caixa da 018 (nenhum fechamento foi feito) ─────────
do $$ begin
  if exists (select 1 from caixa_fechamentos) then raise exception 'Já existe fechamento de caixa; revisar a migração antes de rodar.'; end if;
end $$;
drop trigger if exists caixa_movimentos_trava on caixa_movimentos;
drop trigger if exists despesas_caixa_trava on despesas;
drop function if exists caixa_movimentos_trava();
drop function if exists despesas_caixa_trava();
drop function if exists fechar_caixa(date, numeric, text);
drop function if exists caixa_previa(date);
drop function if exists caixa_fechado_ate();
drop table caixa_fechamentos;

-- ───────── 1. Contas ─────────
create table contas_financeiras (
  id     smallint primary key,
  nome   text not null unique,
  tipo   text not null check (tipo in ('caixa', 'banco', 'externa')),
  ordem  smallint not null,
  ativo  boolean not null default true
);
insert into contas_financeiras (id, nome, tipo, ordem) values
  (1, 'Caixa interno', 'caixa', 1),
  (2, 'Banco', 'banco', 2),
  (3, 'Outra fonte (fora do caixa e do banco)', 'externa', 3);
alter table contas_financeiras enable row level security;
create policy autorizados_ler on contas_financeiras for select to authenticated using (usuario_autorizado());
create policy admin_alterar on contas_financeiras for update to authenticated using (usuario_admin()) with check (usuario_admin());
grant select on contas_financeiras to authenticated;
grant update (nome, ativo) on contas_financeiras to authenticated;

-- ───────── 2. Títulos ─────────
create table titulos (
  id              bigint generated always as identity primary key,
  natureza        text not null check (natureza in ('pagar', 'receber')),
  origem          text not null check (origem in ('despesa', 'diaria')),
  despesa_id      bigint references despesas on delete cascade,
  dia_diarista_id bigint unique references dia_diaristas on delete cascade,
  funcionario_id  bigint references funcionarios,
  pessoa          text,                              -- quem recebe (a pagar) ou quem paga (a receber)
  descricao       text not null,
  documento       text,
  emissao         date not null,
  vencimento      date not null,
  parcela         smallint not null default 1,
  parcelas        smallint not null default 1,
  valor           numeric(12,2) not null check (valor > 0),
  criado_em       timestamptz not null default now(),
  criado_por      text default lower(auth.jwt() ->> 'email'),
  check ((origem = 'despesa') = (despesa_id is not null)),
  check ((origem = 'diaria') = (dia_diarista_id is not null)),
  check (parcela between 1 and parcelas)
);
create index on titulos (despesa_id);
create index on titulos (vencimento);
alter table titulos enable row level security;
create policy autorizados_ler on titulos for select to authenticated using (usuario_autorizado());
grant select on titulos to authenticated;

-- ───────── 3. Livro caixa ─────────
create sequence recibo_seq;
create table livro_caixa (
  id              bigint generated always as identity primary key,
  data            date not null,
  conta_id        smallint not null references contas_financeiras,
  sentido         char(1) not null check (sentido in ('C', 'D')),   -- C = crédito (entra), D = débito (sai)
  valor           numeric(12,2) not null check (valor > 0),
  tipo            text not null check (tipo in ('pagamento', 'recebimento', 'entrada', 'retirada', 'transferencia', 'ajuste', 'abertura', 'estorno')),
  historico       text not null,
  pessoa          text,
  titulo_id       bigint references titulos,
  estorno_de      bigint unique references livro_caixa,
  par_id          bigint references livro_caixa,                    -- transferência: a outra perna
  forma_pagamento text,
  documento       text,
  recibo          bigint not null unique default nextval('recibo_seq'),
  criado_em       timestamptz not null default now(),
  criado_por      text default lower(auth.jwt() ->> 'email')
);
create index on livro_caixa (conta_id, data);
create index on livro_caixa (titulo_id);
alter table livro_caixa enable row level security;
create policy autorizados_ler on livro_caixa for select to authenticated using (usuario_autorizado());
grant select on livro_caixa to authenticated;

-- impressões de recibo (a partir da segunda, sai marcado "2ª via")
create table recibo_impressoes (
  id          bigint generated always as identity primary key,
  livro_id    bigint not null references livro_caixa,
  impresso_em timestamptz not null default now(),
  impresso_por text default lower(auth.jwt() ->> 'email')
);
create index on recibo_impressoes (livro_id);
alter table recibo_impressoes enable row level security;
create policy autorizados_ler on recibo_impressoes for select to authenticated using (usuario_autorizado());
grant select on recibo_impressoes to authenticated;

-- registra a impressão e devolve quantas vezes cada recibo já tinha sido impresso antes
create function registrar_impressao(p_ids bigint[]) returns table (livro_id bigint, anteriores bigint)
language plpgsql security definer set search_path = public as $$
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  return query select l.id, (select count(*) from recibo_impressoes r where r.livro_id = l.id) from livro_caixa l where l.id = any(p_ids);
  insert into recibo_impressoes (livro_id) select id from livro_caixa where id = any(p_ids);
end $$;
revoke execute on function registrar_impressao(bigint[]) from public, anon;
grant execute on function registrar_impressao(bigint[]) to authenticated;

-- ───────── 4. Fechamento diário por conta ─────────
create table caixa_fechamentos (
  conta_id       smallint not null references contas_financeiras,
  data           date not null,
  desde          date,                              -- null = abertura do controle (todo o histórico)
  saldo_inicial  numeric(12,2) not null,
  creditos       numeric(12,2) not null,
  debitos        numeric(12,2) not null,
  saldo_sistema  numeric(12,2) not null,
  contado        numeric(12,2) not null check (contado >= 0),
  diferenca      numeric(12,2) generated always as (contado - saldo_sistema) stored,
  saldo_final    numeric(12,2) generated always as (contado) stored,
  observacao     text,
  fechado_por    text not null default lower(auth.jwt() ->> 'email'),
  fechado_em     timestamptz not null default now(),
  primary key (conta_id, data)
);
alter table caixa_fechamentos enable row level security;
create policy autorizados_ler on caixa_fechamentos for select to authenticated using (usuario_autorizado());
grant select on caixa_fechamentos to authenticated;

-- ───────── 5. Dados que já existem ─────────
alter table despesas alter column fonte drop not null;   -- "pago com" passa a ser a baixa no livro; a coluna fica como histórico

insert into titulos (natureza, origem, despesa_id, pessoa, descricao, documento, emissao, vencimento, valor, criado_em, criado_por)
select 'pagar', 'despesa', d.id, d.fornecedor, d.descricao, d.documento, d.data, d.data, d.valor, d.criado_em, d.criado_por
from despesas d order by d.data, d.id;

with x as (
  select 'P' k, d.id ord, d.data, case when d.fonte = 'outra' then 3 else 1 end conta, 'D' sentido, d.valor, 'pagamento' tipo,
         d.descricao historico, d.fornecedor pessoa, t.id titulo, d.forma_pagamento forma, d.documento doc, d.criado_em, d.criado_por
  from despesas d join titulos t on t.despesa_id = d.id
  union all
  select 'M', m.id, m.data, 1, case when m.tipo in ('aporte', 'sobra') then 'C' else 'D' end, m.valor,
         case m.tipo when 'aporte' then 'entrada' when 'devolucao' then 'retirada' else 'ajuste' end,
         coalesce(nullif(trim(m.descricao), ''), case m.tipo when 'aporte' then 'Entrada de dinheiro' when 'devolucao' then 'Retirada' when 'sobra' then 'Ajuste: sobra' else 'Ajuste: falta' end),
         null, null, null, null, m.criado_em, m.criado_por
  from caixa_movimentos m)
insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, titulo_id, forma_pagamento, documento, criado_em, criado_por)
select data, conta, sentido, valor, tipo, historico, pessoa, titulo, forma, doc, criado_em, criado_por
from x order by data, case sentido when 'C' then 0 else 1 end, k, ord;

revoke insert, update, delete on caixa_movimentos from authenticated;

-- ───────── 6. Visões ─────────
create view v_titulos with (security_invoker = true) as
select t.*, coalesce(p.pago, 0) as pago, t.valor - coalesce(p.pago, 0) as saldo, p.ultimo_pagamento, p.contas,
  case when t.valor - coalesce(p.pago, 0) <= 0 then 'pago'
       when coalesce(p.pago, 0) > 0 then 'parcial'
       when t.vencimento < (now() at time zone 'America/Fortaleza')::date then 'vencido'
       else 'aberto' end as situacao
from titulos t
left join lateral (
  select sum(case when l.sentido = (case t.natureza when 'pagar' then 'D' else 'C' end) then l.valor else -l.valor end) as pago,
         max(l.data) filter (where l.estorno_de is null) as ultimo_pagamento,
         string_agg(distinct c.nome, ', ') as contas
  from livro_caixa l join contas_financeiras c on c.id = l.conta_id
  where l.titulo_id = t.id) p on true;
grant select on v_titulos to authenticated;

-- saldo de uma conta até um dia (inclusive)
create function saldo_conta(p_conta smallint, p_ate date) returns numeric
language sql stable security definer set search_path = public as $$
  select case when usuario_autorizado() then coalesce(sum(case sentido when 'C' then valor else -valor end), 0) end
  from livro_caixa where conta_id = p_conta and data <= p_ate $$;
revoke execute on function saldo_conta(smallint, date) from public, anon;
grant execute on function saldo_conta(smallint, date) to authenticated;

-- ───────── 7. Regras do livro ─────────
create function hoje_br() returns date language sql stable as $$ select (now() at time zone 'America/Fortaleza')::date $$;

create function livro_trava() returns trigger
language plpgsql set search_path = public as $$
declare f date;
begin
  if tg_op = 'UPDATE' and current_setting('copaf.desvincular', true) = 'sim' and new.titulo_id is null
     and (to_jsonb(new) - 'titulo_id') = (to_jsonb(old) - 'titulo_id') then
    return new;
  end if;
  if tg_op <> 'INSERT' then
    raise exception 'Lançamento do livro caixa não pode ser alterado nem excluído. Para corrigir, faça um estorno.';
  end if;
  if new.data > hoje_br() then raise exception 'Não é possível lançar no livro caixa com data futura.'; end if;
  select max(data) into f from caixa_fechamentos where conta_id = new.conta_id;
  if new.data <= f then
    raise exception 'O livro de % está fechado até %; lance com data posterior.', (select nome from contas_financeiras where id = new.conta_id), to_char(f, 'DD/MM/YYYY');
  end if;
  return new;
end $$;
create trigger livro_trava before insert or update or delete on livro_caixa for each row execute function livro_trava();

-- desliga do título os lançamentos (já estornados) de títulos que vão ser apagados
create function desvincular_livro(p_titulos bigint[]) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform set_config('copaf.desvincular', 'sim', true);
  update livro_caixa set titulo_id = null where titulo_id = any(p_titulos);
  perform set_config('copaf.desvincular', '', true);
end $$;
revoke execute on function desvincular_livro(bigint[]) from public, anon, authenticated;

-- quanto já foi pago (a pagar) ou recebido (a receber) de um título
create function titulo_pago(p_titulo bigint) returns numeric
language sql stable set search_path = public as $$
  select coalesce(sum(case when l.sentido = (case t.natureza when 'pagar' then 'D' else 'C' end) then l.valor else -l.valor end), 0)
  from titulos t left join livro_caixa l on l.titulo_id = t.id where t.id = p_titulo $$;

-- ───────── 8. Baixa de títulos (pagar ou receber) ─────────
create function pagar_titulos(p_ids bigint[], p_data date, p_conta smallint, p_forma text default null, p_valor numeric default null, p_documento text default null)
returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare t titulos; s numeric; v numeric; r livro_caixa;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if p_ids is null or cardinality(p_ids) = 0 then raise exception 'Escolha ao menos uma conta.'; end if;
  if p_valor is not null and cardinality(p_ids) > 1 then raise exception 'Pagamento parcial só para uma conta por vez.'; end if;
  if not exists (select 1 from contas_financeiras where id = p_conta and ativo) then raise exception 'Escolha a conta (Caixa ou Banco).'; end if;
  for t in select * from titulos where id = any(p_ids) order by vencimento, id for update loop
    s := t.valor - titulo_pago(t.id);
    if s <= 0 then raise exception 'A conta "%" já está quitada.', t.descricao; end if;
    v := coalesce(p_valor, s);
    if v <= 0 or v > s then raise exception 'O valor do pagamento de "%" deve ser maior que zero e no máximo %.', t.descricao, s; end if;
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
revoke execute on function pagar_titulos(bigint[], date, smallint, text, numeric, text) from public, anon;
grant execute on function pagar_titulos(bigint[], date, smallint, text, numeric, text) to authenticated;

-- ───────── 9. Lançamentos avulsos e transferências ─────────
-- p_tipo: entrada | retirada | sobra | falta | abertura
create function lancar_livro(p_data date, p_conta smallint, p_tipo text, p_valor numeric, p_historico text, p_pessoa text default null, p_forma text default null, p_documento text default null)
returns livro_caixa
language plpgsql security definer set search_path = public as $$
declare r livro_caixa;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if p_tipo in ('sobra', 'falta', 'abertura') and not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa lançam ajustes e saldo de abertura.'; end if;
  if p_tipo not in ('entrada', 'retirada', 'sobra', 'falta', 'abertura') then raise exception 'Tipo de lançamento inválido.'; end if;
  if p_tipo = 'abertura' and exists (select 1 from livro_caixa where conta_id = p_conta) then raise exception 'Saldo de abertura só no primeiro lançamento da conta.'; end if;
  if (select tipo from contas_financeiras where id = p_conta) = 'externa' then raise exception 'Em "Outra fonte" só entram pagamentos de contas.'; end if;
  if coalesce(trim(p_historico), '') = '' then raise exception 'Informe o histórico do lançamento.'; end if;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, forma_pagamento, documento)
    values (p_data, p_conta, case when p_tipo in ('entrada', 'sobra', 'abertura') then 'C' else 'D' end, p_valor,
            case p_tipo when 'sobra' then 'ajuste' when 'falta' then 'ajuste' else p_tipo end,
            trim(p_historico), nullif(trim(p_pessoa), ''), nullif(trim(p_forma), ''), nullif(trim(p_documento), ''))
    returning * into r;
  return r;
end $$;
revoke execute on function lancar_livro(date, smallint, text, numeric, text, text, text, text) from public, anon;
grant execute on function lancar_livro(date, smallint, text, numeric, text, text, text, text) to authenticated;

create function transferir(p_data date, p_de smallint, p_para smallint, p_valor numeric, p_historico text default null)
returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare a livro_caixa; b livro_caixa; h text;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if p_de = p_para then raise exception 'Escolha contas diferentes.'; end if;
  if exists (select 1 from contas_financeiras where id in (p_de, p_para) and (tipo = 'externa' or not ativo)) then raise exception 'Transferência só entre Caixa e Banco.'; end if;
  h := coalesce(nullif(trim(p_historico), ''), 'Transferência de ' || (select nome from contas_financeiras where id = p_de) || ' para ' || (select nome from contas_financeiras where id = p_para));
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico) values (p_data, p_de, 'D', p_valor, 'transferencia', h) returning * into a;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, par_id) values (p_data, p_para, 'C', p_valor, 'transferencia', h, a.id) returning * into b;
  return next a; return next b;
end $$;
revoke execute on function transferir(date, smallint, smallint, numeric, text) from public, anon;
grant execute on function transferir(date, smallint, smallint, numeric, text) to authenticated;

-- ───────── 10. Estorno ─────────
create function estornar_lancamento(p_id bigint, p_motivo text) returns setof livro_caixa
language plpgsql security definer set search_path = public as $$
declare o livro_caixa; par livro_caixa; r livro_caixa; x livro_caixa;
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa podem estornar lançamentos.'; end if;
  if coalesce(trim(p_motivo), '') = '' then raise exception 'Informe o motivo do estorno.'; end if;
  select * into o from livro_caixa where id = p_id;
  if not found then raise exception 'Lançamento não encontrado.'; end if;
  if o.tipo = 'estorno' then raise exception 'Um estorno não pode ser estornado; faça um novo lançamento.'; end if;
  -- transferência: estorna as duas pernas
  select * into par from livro_caixa where (o.par_id is not null and id = o.par_id) or par_id = o.id;
  for x in select * from livro_caixa where id in (o.id, par.id) order by id loop
    if exists (select 1 from livro_caixa where estorno_de = x.id) then raise exception 'Este lançamento já foi estornado.'; end if;
    insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, pessoa, titulo_id, estorno_de, forma_pagamento, documento)
      values (hoje_br(), x.conta_id, case x.sentido when 'C' then 'D' else 'C' end, x.valor, 'estorno',
              format('Estorno do recibo nº %s (%s): %s', x.recibo, to_char(x.data, 'DD/MM/YYYY'), trim(p_motivo)),
              x.pessoa, x.titulo_id, x.id, x.forma_pagamento, x.documento)
      returning * into r;
    return next r;
  end loop;
end $$;
revoke execute on function estornar_lancamento(bigint, text) from public, anon;
grant execute on function estornar_lancamento(bigint, text) to authenticated;

-- ───────── 11. Despesas: salvar (com o pagamento) e excluir ─────────
-- p_d: data, competencia (aaaa-mm-01), meses_rateio, categoria_id, descricao, fornecedor, valor, forma_pagamento, documento, comprovante_path
-- p_pag: { "modo": "agora" | "prazo", "conta": 1|2|3, "forma": "...", "data_pagamento": "aaaa-mm-dd",
--          "vencimento": "aaaa-mm-dd", "parcelas": n }   (ignorado na alteração de despesa que já tem pagamento)
create function salvar_despesa(p_id bigint, p_d jsonb, p_pag jsonb) returns bigint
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
    if pago > 0 then   -- só atualiza os dados descritivos dos títulos
      update titulos set pessoa = nullif(trim(p_d ->> 'fornecedor'), ''), descricao = trim(p_d ->> 'descricao'), documento = nullif(trim(p_d ->> 'documento'), '')
      where despesa_id = v_id;
      return v_id;
    end if;
    -- sem pagamento (ou com pagamento estornado): refaz os títulos conforme o novo pagamento
    perform desvincular_livro(array(select id from titulos where despesa_id = v_id));
    delete from titulos where despesa_id = v_id;
  end if;

  select * into d from despesas where id = v_id;
  if p_pag ->> 'modo' = 'agora' then
    insert into titulos (natureza, origem, despesa_id, pessoa, descricao, documento, emissao, vencimento, valor)
      values ('pagar', 'despesa', v_id, d.fornecedor, d.descricao, d.documento, d.data, coalesce((p_pag ->> 'data_pagamento')::date, d.data), d.valor)
      returning id into tid;
    perform pagar_titulos(array[tid], coalesce((p_pag ->> 'data_pagamento')::date, d.data), (p_pag ->> 'conta')::smallint,
                          coalesce(p_pag ->> 'forma', d.forma_pagamento), null, d.documento);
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
    raise exception 'Escolha se a despesa foi paga agora ou fica a prazo.';
  end if;
  return v_id;
end $$;
revoke execute on function salvar_despesa(bigint, jsonb, jsonb) from public, anon;
grant execute on function salvar_despesa(bigint, jsonb, jsonb) to authenticated;

create function excluir_despesa(p_id bigint) returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa excluem despesas.'; end if;
  if (select coalesce(sum(titulo_pago(id)), 0) from titulos where despesa_id = p_id) > 0 then
    raise exception 'Esta despesa tem pagamento no Livro Caixa. Estorne o pagamento antes de excluir.';
  end if;
  perform desvincular_livro(array(select id from titulos where despesa_id = p_id));
  delete from despesas where id = p_id returning comprovante_path into c;
  return c;
end $$;
revoke execute on function excluir_despesa(bigint) from public, anon;
grant execute on function excluir_despesa(bigint) to authenticated;

revoke insert, update, delete on despesas from authenticated;

-- ───────── 12. Diárias geram conta a pagar ─────────
create function dia_diaristas_titulo() returns trigger
language plpgsql security definer set search_path = public as $$
declare t titulos; nome text; h text;
begin
  if tg_op = 'DELETE' then
    select * into t from titulos where dia_diarista_id = old.id;
    if found then
      if titulo_pago(t.id) > 0 then
        raise exception 'A diária de % (%) já foi paga. Estorne o pagamento no Livro Caixa antes de remover o diarista.', t.pessoa, to_char(old.data, 'DD/MM/YYYY');
      end if;
      perform desvincular_livro(array[t.id]);
    end if;
    return old;
  end if;
  select f.nome into nome from funcionarios f where f.id = new.funcionario_id;
  h := 'Diária de ' || to_char(new.data, 'DD/MM/YYYY') || coalesce(' · ' || nullif(trim(new.funcao), ''), '');
  if tg_op = 'INSERT' then
    insert into titulos (natureza, origem, dia_diarista_id, funcionario_id, pessoa, descricao, emissao, vencimento, valor)
      values ('pagar', 'diaria', new.id, new.funcionario_id, nome, h, new.data, new.data, new.valor);
    return new;
  end if;
  select * into t from titulos where dia_diarista_id = new.id;
  if not found then return new; end if;   -- diária anterior à virada: sem conta a pagar
  if (new.valor <> old.valor or new.funcionario_id <> old.funcionario_id or new.data <> old.data)
     and titulo_pago(t.id) > 0 then
    raise exception 'A diária de % já tem pagamento no Livro Caixa. Estorne o pagamento antes de alterar.', t.pessoa;
  end if;
  update titulos set funcionario_id = new.funcionario_id, pessoa = nome, descricao = h, emissao = new.data, vencimento = new.data, valor = new.valor
  where id = t.id;
  return new;
end $$;
create trigger dia_diaristas_titulo_ins after insert on dia_diaristas for each row execute function dia_diaristas_titulo();
create trigger dia_diaristas_titulo_upd after update on dia_diaristas for each row execute function dia_diaristas_titulo();
create trigger dia_diaristas_titulo_del before delete on dia_diaristas for each row execute function dia_diaristas_titulo();

-- ───────── 13. Fechamento diário por conta ─────────
create function caixa_fechado_ate(p_conta smallint) returns date
language sql stable security definer set search_path = public as $$ select max(data) from caixa_fechamentos where conta_id = p_conta $$;
grant execute on function caixa_fechado_ate(smallint) to authenticated;

create function caixa_previa(p_conta smallint, p_data date)
returns table (desde date, saldo_inicial numeric, creditos numeric, debitos numeric, saldo_sistema numeric)
language plpgsql stable security definer set search_path = public as $$
declare f date := caixa_fechado_ate(p_conta); ini numeric := 0;
begin
  if not usuario_autorizado() then raise exception 'Sem permissão.'; end if;
  if f is not null then select saldo_final into ini from caixa_fechamentos where conta_id = p_conta and data = f; end if;
  return query
    with mv as (select sentido, valor from livro_caixa where conta_id = p_conta and data <= p_data and (f is null or data > f))
    select case when f is null then null else f + 1 end, ini,
      coalesce((select sum(valor) from mv where sentido = 'C'), 0),
      coalesce((select sum(valor) from mv where sentido = 'D'), 0),
      ini + coalesce((select sum(case sentido when 'C' then valor else -valor end) from mv), 0);
end $$;
revoke execute on function caixa_previa(smallint, date) from public, anon;
grant execute on function caixa_previa(smallint, date) to authenticated;

create function fechar_caixa(p_conta smallint, p_data date, p_contado numeric, p_obs text default null) returns caixa_fechamentos
language plpgsql security definer set search_path = public as $$
declare f date; p record; d date; r caixa_fechamentos; dif numeric;
begin
  if not usuario_caixa() then raise exception 'Só os usuários liberados para o caixa podem fechar o caixa.'; end if;
  perform pg_advisory_xact_lock(919019, p_conta);
  if (select tipo from contas_financeiras where id = p_conta) not in ('caixa', 'banco') then raise exception 'Esta conta não tem fechamento.'; end if;
  f := caixa_fechado_ate(p_conta);
  if p_data is null or p_contado is null or p_contado < 0 then raise exception 'Informe o dia e o saldo conferido.'; end if;
  if p_data > hoje_br() then raise exception 'Não é possível fechar um dia futuro.'; end if;
  if f is not null and p_data <= f then raise exception 'Esta conta já está fechada até %.', to_char(f, 'DD/MM/YYYY'); end if;
  if f is not null then
    select min(data) into d from livro_caixa where conta_id = p_conta and data > f and data < p_data;
    if d is not null then raise exception 'Feche primeiro o dia %, que tem movimento.', to_char(d, 'DD/MM/YYYY'); end if;
  end if;
  select * into p from caixa_previa(p_conta, p_data);
  dif := round(p_contado, 2) - p.saldo_sistema;
  if dif <> 0 then   -- a diferença vira ajuste no próprio dia, antes de fechar
    insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico)
      values (p_data, p_conta, case when dif > 0 then 'C' else 'D' end, abs(dif), 'ajuste',
              case when dif > 0 then 'Ajuste: sobra' else 'Ajuste: falta' end || ' na conferência do fechamento');
  end if;
  insert into caixa_fechamentos (conta_id, data, desde, saldo_inicial, creditos, debitos, saldo_sistema, contado, observacao)
    values (p_conta, p_data, p.desde, p.saldo_inicial, p.creditos, p.debitos, p.saldo_sistema, round(p_contado, 2), nullif(trim(p_obs), ''))
    returning * into r;
  return r;
end $$;
revoke execute on function fechar_caixa(smallint, date, numeric, text) from public, anon;
grant execute on function fechar_caixa(smallint, date, numeric, text) to authenticated;


-- ───── testes ─────
select set_config('request.jwt.claims', '{"email":"fariasgilmar438@gmail.com"}', true);
do $$
declare h date := hoje_br(); msg text := ''; ok boolean; s_old numeric; s_new numeric; dia date; fid bigint; ddid bigint; tid bigint; r livro_caixa; did bigint; n int; p record; c1 numeric; c2 numeric;
begin
  -- 1) migração: um título por despesa, saldo do caixa igual ao cálculo antigo
  if (select count(*) from titulos) <> (select count(*) from despesas) then raise exception 'falha 1a'; end if;
  if (select count(*) from livro_caixa) <> (select count(*) from despesas) + (select count(*) from caixa_movimentos) then raise exception 'falha 1b'; end if;
  select (select coalesce(sum(case when tipo in ('aporte','sobra') then valor else -valor end),0) from caixa_movimentos)
       - (select coalesce(sum(valor),0) from despesas where fonte = 'caixa') into s_old;
  s_new := saldo_conta(1::smallint, h);
  if s_old <> s_new then raise exception 'falha 1c % %', s_old, s_new; end if;
  if exists (select 1 from v_titulos where situacao <> 'pago') then raise exception 'falha 1d'; end if;
  msg := msg || format('saldo caixa %s; ', s_new);

  -- 2) diária gera conta a pagar; pagar; não altera paga; estorno; remove
  select max(data) into dia from dias_producao where data <= h;
  insert into funcionarios (nome, vinculo) values ('TESTE DIARISTA', 'diarista') returning id into fid;
  insert into dia_diaristas (data, funcionario_id, funcao, valor) values (dia, fid, 'teste', 95) returning id into ddid;
  select id into tid from titulos where dia_diarista_id = ddid;
  if tid is null or (select valor from titulos where id = tid) <> 95 or (select vencimento from titulos where id = tid) <> dia then raise exception 'falha 2a'; end if;
  update dia_diaristas set valor = 100 where id = ddid;   -- em aberto: acompanha
  if (select valor from titulos where id = tid) <> 100 then raise exception 'falha 2b'; end if;
  select * into r from pagar_titulos(array[tid], h, 1::smallint, 'Dinheiro');
  if r.sentido <> 'D' or r.valor <> 100 or (select situacao from v_titulos where id = tid) <> 'pago' then raise exception 'falha 2c'; end if;
  ok := false; begin update dia_diaristas set valor = 120 where id = ddid; exception when others then ok := true; end; if not ok then raise exception 'falha 2d'; end if;
  ok := false; begin delete from dia_diaristas where id = ddid; exception when others then ok := true; end; if not ok then raise exception 'falha 2e'; end if;
  perform estornar_lancamento(r.id, 'teste');
  if (select situacao from v_titulos where id = tid) = 'pago' or saldo_conta(1::smallint, h) <> s_new then raise exception 'falha 2f'; end if;
  ok := false; begin perform estornar_lancamento(r.id, 'de novo'); exception when others then ok := true; end; if not ok then raise exception 'falha 2g'; end if;
  delete from dia_diaristas where id = ddid;
  if exists (select 1 from titulos where id = tid) then raise exception 'falha 2h'; end if;
  msg := msg || 'diaria ok; ';

  -- 3) despesa paga agora no banco; despesa a prazo em 3 parcelas
  did := salvar_despesa(null, jsonb_build_object('data', h, 'competencia', date_trunc('month', h)::date, 'categoria_id', (select min(id) from despesa_categorias),
           'descricao', 'teste banco', 'fornecedor', 'X', 'valor', 200), jsonb_build_object('modo', 'agora', 'conta', 2, 'forma', 'Pix'));
  if saldo_conta(2::smallint, h) <> -200 then raise exception 'falha 3a'; end if;
  did := salvar_despesa(null, jsonb_build_object('data', h, 'competencia', date_trunc('month', h)::date, 'categoria_id', (select min(id) from despesa_categorias),
           'descricao', 'teste prazo', 'valor', 100), jsonb_build_object('modo', 'prazo', 'vencimento', h + 10, 'parcelas', 3));
  select count(*) into n from titulos where despesa_id = did;
  if n <> 3 or (select string_agg(valor::text, ',' order by parcela) from titulos where despesa_id = did) <> '33.33,33.33,33.34' then raise exception 'falha 3b'; end if;
  if (select max(vencimento) from titulos where despesa_id = did) <> (h + 10 + interval '2 months')::date then raise exception 'falha 3c'; end if;
  -- alterar (sem pagamento): vira 90 pago agora no caixa
  perform salvar_despesa(did, jsonb_build_object('data', h, 'competencia', date_trunc('month', h)::date, 'categoria_id', (select min(id) from despesa_categorias),
           'descricao', 'teste prazo alterado', 'valor', 90), jsonb_build_object('modo', 'agora', 'conta', 1, 'forma', 'Dinheiro'));
  if (select count(*) from titulos where despesa_id = did) <> 1 or saldo_conta(1::smallint, h) <> s_new - 90 then raise exception 'falha 3d'; end if;
  -- paga: não muda valor, não exclui; estorna e exclui
  ok := false; begin perform salvar_despesa(did, jsonb_build_object('data', h, 'competencia', date_trunc('month', h)::date, 'categoria_id', (select min(id) from despesa_categorias), 'descricao', 'x', 'valor', 80), '{}'); exception when others then ok := true; end;
  if not ok then raise exception 'falha 3e'; end if;
  ok := false; begin perform excluir_despesa(did); exception when others then ok := true; end; if not ok then raise exception 'falha 3f'; end if;
  perform estornar_lancamento((select l.id from livro_caixa l join titulos t on t.id = l.titulo_id where t.despesa_id = did and l.tipo = 'pagamento'), 'teste');
  perform excluir_despesa(did);
  if exists (select 1 from despesas where id = did) or saldo_conta(1::smallint, h) <> s_new then raise exception 'falha 3g'; end if;
  msg := msg || 'despesas ok; ';

  -- 4) transferência e estorno das duas pernas
  c1 := saldo_conta(1::smallint, h); c2 := saldo_conta(2::smallint, h);
  select * into r from transferir(h, 1::smallint, 2::smallint, 50) limit 1;
  if saldo_conta(1::smallint, h) <> c1 - 50 or saldo_conta(2::smallint, h) <> c2 + 50 then raise exception 'falha 4a'; end if;
  perform estornar_lancamento((select id from livro_caixa where tipo = 'transferencia' and conta_id = 2 order by id desc limit 1), 'teste');
  if saldo_conta(1::smallint, h) <> c1 or saldo_conta(2::smallint, h) <> c2 then raise exception 'falha 4b'; end if;

  -- 5) livro não se altera; data futura não; não liberado não estorna nem abre saldo
  ok := false; begin update livro_caixa set valor = 1 where id = r.id; exception when others then ok := true; end; if not ok then raise exception 'falha 5a'; end if;
  ok := false; begin perform lancar_livro(h + 1, 1::smallint, 'entrada', 10, 'x'); exception when others then ok := true; end; if not ok then raise exception 'falha 5b'; end if;
  perform set_config('request.jwt.claims', '{"email":"ninguem@teste.com"}', true);
  ok := false; begin perform lancar_livro(h, 1::smallint, 'entrada', 10, 'x'); exception when others then ok := true; end; if not ok then raise exception 'falha 5c'; end if;
  perform set_config('request.jwt.claims', '{"email":"fariasgilmar438@gmail.com"}', true);

  -- 6) fechamento do caixa com falta de 10; dia fechado não aceita lançamento
  select * into p from caixa_previa(1::smallint, h);
  perform fechar_caixa(1::smallint, h, p.saldo_sistema - 10, 'teste');
  if saldo_conta(1::smallint, h) <> p.saldo_sistema - 10 then raise exception 'falha 6a'; end if;
  ok := false; begin perform lancar_livro(h, 1::smallint, 'entrada', 10, 'x'); exception when others then ok := true; end; if not ok then raise exception 'falha 6b'; end if;
  perform lancar_livro(h, 2::smallint, 'entrada', 10, 'banco segue aberto');

  -- 7) impressão: 1ª via e 2ª via
  if (select anteriores from registrar_impressao(array[r.id])) <> 0 or (select anteriores from registrar_impressao(array[r.id])) <> 1 then raise exception 'falha 7'; end if;

  raise exception 'TESTE OK (desfeito): %', msg || format('titulos %s, livro %s', (select count(*) from titulos), (select count(*) from livro_caixa));
end $$;
