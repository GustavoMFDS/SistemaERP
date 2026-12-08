# Offline PDV (Etapa 13)

Objetivo: permitir que o PDV continue operando em quedas de rede **curtas/intermitentes**, registrando vendas localmente e sincronizando depois, sem duplicar lançamentos.

## Escopo (MVP)

- Persistência local: fila de requisições no `localStorage` (browser), isolada por tenant + usuário
- Fila de eventos: cada venda (`POST /api/v1/sales`) é registrada como um item na fila
- Sincronização posterior: ao voltar online, o frontend drena a fila em ordem
- Segurança/consistência: idempotência no backend para retries (`Idempotency-Key`)

## Frontend

- Página: `web/src/pages/PDVPage.tsx`
- Fila: `web/src/lib/offlineQueue.ts`

Fluxo:
1. PDV monta e tenta sincronizar pendências se `navigator.onLine`.
2. Em `Finalizar`, uma trava síncrona permite apenas uma intenção em voo; uma única `Idempotency-Key` é gerada.
3. **Write-ahead:** antes do primeiro `POST`, a intenção completa é persistida na fila local com essa chave. Se o browser não conseguir persistir a intenção (por exemplo, quota/storage indisponível), nenhum request de venda é enviado.
4. Se o browser estiver offline, a venda já permanece pendente. Se a resposta se perder após o envio, a mesma intenção/chave já persistida é reutilizada no retry.
5. Evento `online` dispara `flushQueue()` para sincronizar.
6. Rejeições permanentes 4xx ficam preservadas como itens que requerem atenção e não bloqueiam vendas posteriores; falhas transitórias/rede interrompem o flush para retry posterior.

Observação: o `cash_session_id` precisa já existir (caixa aberto previamente). Este MVP não tenta “abrir caixa offline”.

## Backend

- Header obrigatório: `Idempotency-Key`
- Rota: `POST /api/v1/sales`
- Implementação:
  - `pg_advisory_xact_lock` serializa concorrência por chave
  - tabela `idempotency_keys` guarda o resultado (sale_id + total)

Migração:
- `backend/migrations/0004_idempotency_keys.up.sql`

## Como testar

1. Abrir o PDV online e carregar produtos.
2. Simular offline no browser (DevTools → Network → Offline).
3. Finalizar uma venda: deve aparecer como “registrada offline (pendente sync)”.
4. Voltar online: o PDV sincroniza automaticamente.

## Seguranca e privacidade operacional

- Após 24 horas, itens ainda não sincronizados deixam de ser reenviados automaticamente e passam para estado de atenção; o registro local é preservado para reconciliação.
- A retenção de idempotência no servidor é de 30 dias. O navegador bloqueia qualquer reenvio (inclusive automático após retry) e vinculação a outro caixa a partir de 28 dias da intenção original, mantendo margem de dois dias. `intentCreatedAt` não é renovado; `createdAt` pode mudar para reabrir a janela automática de 24h. Registros de clientes antigos com tentativa anterior e sem timestamp original confiável, datas inválidas ou futuras ficam em atenção sem replay. Nenhum registro é apagado pelo bloqueio; confira no servidor antes de descartar ou realizar ajuste manual. Não é proteção contra manipulação deliberada do relógio/armazenamento do cliente.
- A fila guarda somente o payload necessario para recriar a venda, o cabecalho `Idempotency-Key` e metadados mínimos de reconciliação (estado/erro/última tentativa).
- Evite incluir dados pessoais sensiveis no payload de venda offline. Quando o cliente for opcional, prefira venda sem identificacao.
- `localStorage` nao e um cofre criptografico. Nao ha chave segura no frontend para criptografia forte sem apoio do usuario/dispositivo.
- O descarte de pendências deve ocorrer pelo fluxo de revisão e confirmação individual no PDV; não há atalho global exposto para apagar a fila sem conciliação.
- Caixa, cache de produtos e fila usam chaves derivadas de `tenant_id + user_id`, impedindo acesso cruzado pelo aplicativo no mesmo navegador. Logout limpa a referência local de caixa e o cache de catálogo, mas não apaga fila offline nem carrinhos suspensos.
- A fila legada global `sistemaemgo:offlineQueue:v1` nunca é executada automaticamente. Se detectada após upgrade, o operador pode importá-la explicitamente para revisão; os itens entram em `attention` e exigem retry manual.
- Ao vincular um item de atenção a um caixa atual, a `Idempotency-Key` original é preservada. Se a operação original já tiver sido commitada com payload diferente, o backend responde conflito em vez de aceitar uma segunda venda sob uma chave nova.
- Cabecalhos sensiveis como `Authorization`, cookies e tokens nao sao persistidos na fila.
- O backend usa `request_hash`: mesma chave + mesmo hash reaproveita o resultado; mesma chave + hash diferente retorna `409 conflict`.



## Cenarios E2E obrigatorios

- duplo clique/submissão concorrente em Finalizar gera apenas uma intenção/requisição de venda;
- falha de `localStorage` antes do write-ahead bloqueia o envio: nenhum `POST /sales` pode sair sem a intenção/chave persistida;
- chamada direta de `POST /sales` sem `Idempotency-Key` deve ser rejeitada;
- venda offline normal e sincronizacao ao reconectar;
- resposta perdida depois de o backend processar a venda: retry deve usar a mesma `Idempotency-Key` e nao duplicar a venda;
- duplo clique em `Finalizar`: somente um POST de venda e uma chave idempotente devem ser emitidos;
- rebind de venda legada/attention para outro caixa: preservar a chave original e bloquear duplicação se o backend já tiver commitado a intenção;
- dois tenants/usuarios no mesmo browser nao compartilham caixa, cache de produtos ou fila;
- rejeicao permanente de um item nao impede a sincronizacao dos itens posteriores;
- item com mais de 24 horas permanece armazenado em estado de atencao, sem exclusao silenciosa;
- intenção de 28 dias ou idade desconhecida não emite POST de venda, não permite retry/rebind e preserva o registro e caixa original; uma intenção recente pode ser reenviada com a mesma chave;
- rebind de venda legada já commitada preserva a chave original e não duplica a venda;
- falha de rede durante logout não limpa estado local nem simula revogação do cookie HttpOnly.

## Ciclo de caixa

- O PDV fecha o caixa chamando `POST /api/v1/cash/sessions/{id}/close`; remover apenas a referência local não encerra uma sessão.
- A migration `0013_single_open_cash_session` cria um índice único parcial para permitir somente uma sessão `open` por tenant/registro.
- Se a migration encontrar duplicatas já abertas, ela aborta e exige reconciliação operacional; não fecha sessões automaticamente.
- A migration `0014_cash_reconciliation` persiste `expected_cash` e `closing_difference`. No fechamento, o backend calcula abertura + pagamentos em dinheiro de vendas finalizadas, compara com o valor declarado e grava/audita a diferença.


## Leitura de codigo de barras

- Produtos possuem `barcode` opcional e a unicidade e por tenant/loja, permitindo o mesmo EAN/GTIN em empresas independentes.
- No PDV, leitores USB/Bluetooth que operam como teclado podem preencher o campo de codigo e enviar `Enter`.
- O primeiro scan adiciona o produto ao carrinho; scans seguintes do mesmo produto incrementam a quantidade em vez de criar linhas duplicadas.
- O PDV tenta resolver primeiro pelo catalogo ja carregado no navegador. Se o codigo nao estiver no cache e houver conexao, consulta `GET /api/v1/products/barcode/{barcode}`.
- Offline, um codigo so pode ser resolvido se o produto estiver no cache local previamente carregado. O sistema nao inventa nem aceita produto desconhecido durante a queda de rede.


## Carrinhos suspensos

Carrinho suspenso e fila offline são conceitos diferentes:

- carrinho suspenso é um rascunho local ainda não finalizado e não possui `Idempotency-Key`;
- fila offline representa uma intenção exata de venda já finalizada pelo operador e persistida por write-ahead;
- carrinhos suspensos são escopados por tenant+usuário no navegador;
- retomar um carrinho não envia nenhuma requisição; o write-ahead só ocorre quando o operador finaliza;
- descontos continuam sujeitos à permissão server-side `sale:discount` quando a venda é enviada ou reexecutada.


## Validade do catálogo offline

- O cache de produtos é escopado por tenant+usuário e guarda `savedAt` junto dos itens.
- O PDV aceita fallback de catálogo por no máximo 24 horas desde a última atualização online bem-sucedida.
- Cache legado sem timestamp é tratado como não confiável para novas vendas até que haja uma atualização online.
- Cache expirado ou inválido não é usado para formar carrinho; o operador precisa reconectar e atualizar o catálogo.
- Carrinhos suspensos retomados online recarregam o catálogo e reaplicam o preço efetivo atual antes de voltar ao carrinho ativo.
- O preço efetivo do PDV segue a mesma regra do backend: `promo_price` positivo quando presente, caso contrário `price_cash`.


### Cores e tamanhos descobertos depois do carregamento inicial

- O catálogo inicial do PDV traz até 200 produtos; ao consultar uma família de cores/tamanhos, a resposta pode conter SKUs não presentes nessa primeira página.
- Esses SKUs ativos descobertos online são adicionados ao cache do **mesmo tenant/usuário**, conservando o timestamp `savedAt` original. **Consultar mais uma opção não renova o limite de validade de 24 horas**.
- Se `localStorage` estiver indisponível ou cheio, a venda **online** continua operando com os produtos recebidos do servidor, mas o navegador avisa que não conseguiu atualizar o cache offline.
- Quando a API não pode ser consultada após recarregar, o operador pode encontrar no seletor os SKUs previamente conhecidos, inclusive variantes; todos os saldos/preços recuperados são apenas referências antigas. A transação continua sujeita à checagem do backend durante a sincronização.
- Essa condição foi coberta por Playwright Chromium com API simulando indisponibilidade de catálogo e refresh normal de sessão. Isso não garante sobrevivência de dados locais após limpeza do navegador, perda do dispositivo ou indisponibilidade de armazenamento.

## Carrinhos suspensos e logout

- Carrinho suspenso é apenas rascunho local, escopado por tenant+usuário; não cria venda nem reserva estoque.
- O navegador mantém no máximo 20 carrinhos suspensos e rejeita o próximo em vez de descartar silenciosamente um rascunho antigo.
- Se houver qualquer item na fila offline de qualquer CNPJ da conta, o logout é bloqueado até sincronização, reconciliação ou descarte explícito. Armazenamento ilegível não vazio também bloqueia a saída. Valores ausentes, vazios, compostos apenas por espaços ou arrays JSON vazios não representam intenções pendentes, em conformidade com a leitura da fila no PDV.
- Após confirmação da revogação no servidor, apenas as chaves de fila originalmente vazias e com conteúdo inalterado são elegíveis para limpeza. Filas modificadas durante a requisição são preservadas. A releitura é complementar ao Web Lock, não um compare-and-delete atômico contra escritores que ignoram o bloqueio.
- A fila legada global também bloqueia logout enquanto não for importada ou descartada explicitamente, evitando que trabalho não escopado fique disponível para o próximo usuário autenticado no mesmo navegador.
- Falha ao revogar a sessão no servidor preserva token e todo o estado local.
- Carrinhos suspensos permanecem salvos no escopo tenant+usuário após logout e reaparecem quando o mesmo operador entra novamente.
- Outro usuário autenticado no mesmo navegador recebe outro namespace e não carrega esses carrinhos pela aplicação.


## Fechamento de caixa com vendas offline

- O caixa não pode ser fechado enquanto existir intenção offline `pending` ou `attention` cujo `cash_session_id` seja a sessão atual.
- A fila legada global `sistemaemgo:offlineQueue:v1` também bloqueia fechamento enquanto não for importada para revisão ou descartada explicitamente; como ela não possui namespace confiável de tenant/usuário, o sistema não presume que seus itens sejam irrelevantes para o caixa atual.
- O operador deve sincronizar ou reconciliar essas vendas antes do fechamento, preservando o período físico/financeiro em que elas ocorreram.
- Carrinho suspenso não bloqueia fechamento porque ainda não é venda nem intenção finalizada e não está vinculado a uma sessão de caixa.
- O bloqueio local complementa, mas não substitui, a validação server-side de sessão aberta usada na criação da venda.

## Proteção de preço em registros offline antigos

Uma venda enfileirada só é elegível para reenvio ou vinculação se todos os itens tiverem `expected_unit_price` numérico, finito e positivo. `unit_price` legado é ignorado pelo servidor e não constitui uma asserção de preço. Ausência ou invalidez do snapshot coloca a intenção em `price_snapshot_missing`, preservando payload, pagamentos, chave e idade original. Não inferir preço atual, converter campo antigo ou gerar nova chave automaticamente. Consulte a venda no servidor antes de descarte ou reconciliação explícita. Os limites de retenção têm precedência. O contrato online da API não muda.
