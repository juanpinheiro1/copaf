-- COPAF - Abatedouro | Novo Caixa interno (cofre) a partir de 01/12/2026 (definido em 09/12/2026)
-- O cofre começou em 01/12/2026 com R$ 8.839,50 contados. O controle antigo fica fechado até 30/11/2026:
-- a diferença entre o saldo do sistema em 30/11 e o valor contado vira um ajuste em 30/11, e o dia é fechado.
-- Dezembro começa com R$ 8.839,50 e segue o controle novo.
begin;

do $$
declare s numeric; dif numeric; ini date := date '2026-11-30';
begin
  if exists (select 1 from caixa_fechamentos where conta_id = 1) then raise exception 'O Caixa interno já tem fechamento; revisar antes de rodar.'; end if;
  select coalesce(sum(case sentido when 'C' then valor else -valor end), 0) into s from livro_caixa where conta_id = 1 and data <= ini;
  if s <> 49757.85 then raise exception 'Saldo do caixa em 30/11 mudou (R$ %); revisar antes de rodar.', s; end if;
  dif := 8839.50 - s;
  insert into livro_caixa (data, conta_id, sentido, valor, tipo, historico, criado_por)
    values (ini, 1, case when dif > 0 then 'C' else 'D' end, abs(dif), 'ajuste',
            'Ajuste de abertura do novo caixa (cofre): saldo do controle antigo em 30/11/2026 R$ 49.757,85; dinheiro no cofre em 01/12/2026 R$ 8.839,50',
            'juanpinheiro1@gmail.com');
  insert into caixa_fechamentos (conta_id, data, desde, saldo_inicial, creditos, debitos, saldo_sistema, contado, observacao, fechado_por)
    select 1, ini, null, 0,
           coalesce(sum(valor) filter (where sentido = 'C' and not (tipo = 'ajuste' and data = ini and historico like 'Ajuste de abertura%')), 0),
           coalesce(sum(valor) filter (where sentido = 'D' and not (tipo = 'ajuste' and data = ini and historico like 'Ajuste de abertura%')), 0),
           s, 8839.50, 'Abertura do novo caixa (cofre) em 01/12/2026 com R$ 8.839,50. Controle anterior encerrado em 30/11/2026.', 'juanpinheiro1@gmail.com'
      from livro_caixa where conta_id = 1 and data <= ini;
end $$;

commit;

select 'ok' as migracao_020,
  (select sum(case sentido when 'C' then valor else -valor end) from livro_caixa where conta_id = 1 and data <= date '2026-11-30') as saldo_30_11,
  (select sum(valor) from livro_caixa where conta_id = 1 and data >= date '2026-12-01' and sentido = 'C') as creditos_dez,
  (select sum(valor) from livro_caixa where conta_id = 1 and data >= date '2026-12-01' and sentido = 'D') as debitos_dez,
  (select sum(case sentido when 'C' then valor else -valor end) from livro_caixa where conta_id = 1) as saldo_hoje;
