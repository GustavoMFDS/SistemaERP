# Esterium ERP Foundation — handoff de aceitação

**Status: BLOCKED — NÃO PRONTO PARA HOMOLOGAÇÃO FÍSICA OU LOJA**

**Data do handoff:** 2026-12-02 (America/Sao_Paulo)

## Candidato

| Item | Valor |
|---|---|
| Repositório | [GustavoMFDS/SistemaERP](https://github.com/GustavoMFDS/SistemaERP) |
| Branch candidata | `codex/foundation-closeout-20261202` |
| PR | [#276 — fixture multiempresa sintética e gates da Foundation](https://github.com/GustavoMFDS/SistemaERP/pull/276), draft |
| Base Foundation | `codex/integration-212-215-20261101` em `baeb6cbb741afd7d109b780f7e31b0fbb46fc523` |
| Head-base revisado | `d46f602f679891b00c9257643cc4181f1f98a2e2` |
| Commit funcional desta revisão | `5737cec07a64b1c5c3ff5deb50ce20e9911dfe69` |
| Commit dos testes focais REV-02 | `64bfbf10b14309dca511a2ced6d3495a49d2ce35` |
| Migrações SQL | Sem alterações; fixture exige schema 56 ou superior e mantém as migrations idênticas |
| Head com gates registrados | `e03c8e402c18c8ab31a32dea35940780da3e9925`; CI #3271 21/21 e Windows Setup #545 tentativa 2 6 success/4 skipped. Este handoff é documental; código/testes focais seguem em `64bfbf10b14309dca511a2ced6d3495a49d2ce35` |
| CI geral hospedado | PASS — [CI #3271](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46967312661), 21/21 no head `e03c8e402c18c8ab31a32dea35940780da3e9925`; [#46959095803](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46959095803), 21/21 no head `2b07cda6c82b5aabc8a01229975e3c41472bda5c`; [#46951714782](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46951714782), 21/21 após rerun no head `b7ee4e3ebe0912c52df523acc187d080223ce197`; [#46941726464](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46941726464), 21/21 no código/teste `64bfbf10b14309dca511a2ced6d3495a49d2ce35` |
| Gate Windows hospedado | PASS — [Windows Setup #545](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46967312685), tentativa 2, 6 success/4 skipped no head `e03c8e402c18c8ab31a32dea35940780da3e9925`; tentativa 1 teve falha no lab ZIP, registrada abaixo. [#544](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46959095809), tentativa 2, 6/4 no head `2b07cda6c82b5aabc8a01229975e3c41472bda5c`; [#543](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46951714663) passou 6/4 no head `b7ee4e3ebe0912c52df523acc187d080223ce197`; [#539](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46946970360) passou no head `d5c0eb5b2e69535e6f6e540b805e8f951fa71d3c`; [#538](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46940860718) e [run de PR](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46941726612) passaram no código/teste `64bfbf10` |
| VM/VirtualBox e ERP existente | Não acessados nem modificados; nenhuma instalação local foi executada |
| `main` | Intocada |

O commit funcional parte da árvore do recurso já integrado ao Foundation. O PR #275
está fechado/mergeado; seus hashes e artefatos são evidência histórica, não mídia
para esta homologação. O CI geral #46941726464 passou 21/21 no head de código e
testes `64bfbf10b14309dca511a2ced6d3495a49d2ce35`; o CI #46951714782 passou 21/21
no head documental `b7ee4e3ebe0912c52df523acc187d080223ce197`; o CI #46959095803
passou 21/21 no head `2b07cda6c82b5aabc8a01229975e3c41472bda5c`. Na primeira tentativa
do #46951714782, o job E2E 1 atingiu o timeout de 25 minutos durante a instalação
das dependências do WebKit via Playwright e foi cancelado; o rerun somente dos jobs
cancelados passou no mesmo SHA, incluindo instalação e execução E2E. O Windows Setup
#543 passou 6/4 no SHA `b7ee4e3ebe0912c52df523acc187d080223ce197`. No #544, primeira
tentativa no SHA `2b07cda6c82b5aabc8a01229975e3c41472bda5c` falhou quando Playwright
não encontrou o heading `Nota fiscal da loja`; diagnóstico também registrou uma
falha `auth_refresh` por deadline e sinal stale. Rerun no mesmo SHA passou: 8 testes
passaram, 4 foram skipped, sem deadline; update assinado e agregador também passaram.
Run terminou `success` na tentativa 2. Causa da falha inicial não estabelecida;
nenhum código foi alterado e #273 segue aberto. O #539 passou no SHA exato #d5;
#538 e o run de PR #46941726612 passaram no código/teste `64bfbf10`.
`unsigned-real-readonly-plan` e os opt-ins independentes ficaram `skipped` pelas
condições/inputs; nenhum workflow foi alterado. O run #537, iniciado antes de incluir
a integração REV-02, foi cancelado como supersedido e não conta como evidência.
ZIP/EDB e os serviços PostgreSQL/Garnet rodaram somente em runners GitHub
descartáveis; nenhuma VM ou instalação do usuário foi acessada. Este handoff muda
somente documentação; aprovação independente da mídia segue necessária antes de
uso físico. A tentativa ZIP anterior continua registrada como falha sem causa
estabelecida.

No head `e03c8e402c18c8ab31a32dea35940780da3e9925`, o CI #3271 passou 21/21.
O Windows Setup #545 terminou `success` na tentativa 2, com 6 jobs `success` e
4 jobs `skipped` por serem opt-ins. Na tentativa 1, o lab ZIP respondeu
`service_unavailable` (HTTP 503) ao login que esperava HTTP 200, registrou deadlines
em `auth_login_identifier` e `product_import` com observações de pool stale e falhou
uma asserção de link de ativação subsequente. O rerun de jobs falhos e do gate
agregado passou sem alteração de código. A causa inicial não foi estabelecida; a
correlação com a pendência Garnet/rate-limit #273 não prova causa-raiz, então #273
continua aberta. Evidência ZIP do rerun: artifact
`esterium-complete-install-browser-evidence-zip`, ID `15657340473`,
`sha256:908a74bd79b7fb6389d595190c54ba33c3a1523995f221d03b61d49c584a90b7`.
Evidência EDB: artifact ID `15654900339`,
`sha256:fcda2a9e78b9b4e2f7c14478ad77f2bfb7ffea43ee37d23d6bc2e316b835f49d`.
O update assinado de laboratório foi publicado como artifact ID `15655595096`,
`sha256:beaed54f01e4f6e1617aaf158f81f3cabf5e7db9a940881da98e02a20a476dd6`.

## Gates locais deste candidato

| Gate | Resultado | Limite |
|---|---|---|
| Testes focais Go | PASS — `go test -count=1 ./internal/homologation ./cmd/esterium-provision-homologation` | Inclui perfis legados, base populada, URL/pgx, lock inventory, caixa aberto e revogação terminal |
| `go test ./...` | PASS — repetido com loopback local permitido pelo gate; primeira execução sandbox bloqueou sockets de testes existentes | Não comprova PostgreSQL/Garnet instalados |
| `go vet ./...` | PASS | Análise estática; não substitui integração |
| Integração PostgreSQL | PASS em #539 nos labs ZIP e EDB; SKIPPED localmente pelo guard de runner Windows/GitHub descartável | Logs provam PGHOST/PGSSLMODE/PGSSLROOTCERT recusados, DML normal aguardando `SHARE` locks e retomando após liberação; cash aberto bloqueia suspend/revoke; cash fechado e venda/item/pagamento sintéticos permanecem íntegros após recusa |
| Web build | PASS — `npm run build` | Build sem E2E de serviço instalado localmente |
| ESLint | PASS — zero erros; um warning pré-existente em `web/src/pages/PDVPage.tsx:434` | Warning fora do diff deste PR |
| Playwright e navegador instalado | PASS no laboratório Windows #539 para ZIP e EDB | `npm run test:e2e -- --list` local descobriu 238 casos/94 arquivos; suíte local não executada |
| `test:assets` + `test:brand` | PASS | Ícones/manifesto e metadados compilados conferidos |
| Parser PowerShell + `git diff --check` + gofmt | PASS | Sintaxe/whitespace; não equivale a assinatura ou Apply |
| CI geral nos heads documentais e no código/testes | PASS — [CI #46959095803](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46959095803), 21/21, `pull_request`, SHA `2b07cda6c82b5aabc8a01229975e3c41472bda5c`; [#46951714782](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46951714782), 21/21 após rerun, SHA `b7ee4e3ebe0912c52df523acc187d080223ce197`; [#46941726464](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46941726464), 21/21, SHA `64bfbf10b14309dca511a2ced6d3495a49d2ce35` | Primeiro E2E 1 em #46951714782 foi cancelado pelo timeout de 25 min durante instalação WebKit; rerun passou. Nenhum workflow foi alterado |
| Windows Setup no head documental atual | PASS — [#544](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46959095809), `pull_request`, tentativa 2, 6 success/4 skipped, SHA `2b07cda6c82b5aabc8a01229975e3c41472bda5c` | Primeira tentativa falhou em uma asserção Playwright e observou um deadline `auth_refresh`; rerun passou 8/12 testes de navegador (4 skipped), rehearsal de update e gate agregado. Causa inicial continua desconhecida; #273 permanece pendente |

## Resolução da revisão de aceite (#276)

| Apontamento | Resolução | Evidência e limite |
|---|---|---|
| REV-01 — adoção do laboratório anterior | Aceita apenas a tripla exata `Esterium Final Laboratorio Ltda` / `Esterium Final` / `00000000000191`, com admin ativo `final-admin@esterium.invalid`; exige recibo protegido, hash de manifesto e publisher aprovados independentemente, serviço ativo, dependências verificadas e base limpa. Adoção gera evento auditável na transação do fixture. | Testes cobrem variantes de identidade, admin incorreto e base com venda; nenhum dado é apagado nem identidade comercial alterada. |
| REV-02 — lifecycle após operações | Provisionamento inicial permanece estrito. Suspensão/revogação com caixa-alvo aberto retorna `ErrOpenCash`; caixa encerrado, venda e demais dados operacionais causam recusa sem apagar ou reescrever registros. Plano manual separa cópias limpas `cash`, `sale`, `unrelated-data` e `lifecycle`. | `TestFixtureRefusalPreservesCashAndSaleRows` passou nos labs ZIP/EDB de #539: cria caixa sintético aberto, verifica recusa; fecha o caixa, grava venda/item/pagamento sintéticos, verifica recusas e preservação. Os cenários físicos com caixa e venda pela aplicação continuam preparados e não executados nesta tarefa, conforme limite sem VM. |
| REV-03 — revogação terminal | `Activate` após `Revoke` retorna erro sanitizado antes de qualquer DML; cashier não é reinserido. `Suspend` continua reversível. | Teste da máquina de estados, teste da mensagem CLI e roteiro lifecycle separado; sem mutação confirmada no caso recusado. |
| PostgreSQL e concorrência | URL pgx é limitada a loopback, user/password/database/port explícitos, CA local e `verify-full`; duplicatas, aliases, fallbacks, query keys extras e qualquer `PG*` ambiente não vazio são recusados. Config efetiva pgx é comparada antes do pool. `SHARE` locks ordenados mais timeout cobrem validação e Apply. | Testes unitários e logs do #539 cobrem parsing/config efetiva, overrides e DML concorrente; nenhuma linha de produto foi alterada pelo UPDATE de prova, que foi revertido. |
| Atualização assinada | Handoff preserva pins independentes antigo/novo de manifesto e publisher, backup local/externo, PLAN, Apply explícito e rollback. | Procedimento preparado; não aplicado a instalação física nesta tarefa. |

## Mudanças e salvaguardas

- Provisionador local assinado cria duas empresas e dois usuários estritamente
  sintéticos, com funções diferentes por tenant, dados mínimos de catálogo e
  estoque, sem vendas, XML ou chamada SEFAZ.
- Provisionamento aceita as identidades-base abaixo, sempre com correspondência
  exata de razão social, nome de exibição e CNPJ:
  `Empresa Padrão` com CNPJ `00000000000000`, ou a identidade marcada
  `Esterium Homologation Synthetic Company [SYNTHETIC-2CO-BASE-01]` com CNPJ
  `00000000000272` para o bootstrap normal, ou o laboratório anterior `Esterium
  Final Laboratorio Ltda` / `Esterium Final` / `00000000000191`, exclusivamente
  com o administrador ativo `final-admin@esterium.invalid`. A adoção legada
  grava um evento auditável `homologation.synthetic.base.adopt` na mesma
  transação do fixture. Para qualquer perfil exige recibo de instalação
  protegido, manifest SHA-256 e publisher aprovados independentemente, serviço
  ERP já ativo e verificação assinada das dependências, TLS `verify-full`,
  schema atual, administrador inicial e memberships padrão, papel PostgreSQL
  sem privilégios elevados e todas as tabelas comerciais/fiscais vazias. A única exceção global é a identidade
  técnica local `local-preflight-<24 hex>` que o serviço ativo cria para
  diagnóstico não fiscal: no máximo uma lease ativa, sem revogação e limitada
  a cinco minutos. Variações de identidade, administrador errado, qualquer
  linha operacional e base populada recusam a fixture sem apagar nem reescrever
  dados. Senhas seguem por stdin; Apply exige opt-in e confirmação literal.
- Cada transação de validação/Apply adquire `SHARE` locks ordenados nas tabelas
  consultadas e alteradas. Escritas normais da aplicação aguardam; timeout,
  deadlock ou falha de lock encerram a transação sem alterações.
- A URL pgx aceita somente autoridade loopback, user/password/database/port
  explícitos, `sslmode=verify-full` com CA local e sem parâmetros duplicados ou
  aliases. Qualquer variável ambiente não vazia `PG*` é recusada e a config
  efetiva do pgx é comparada com a URL antes de abrir o pool.
- `Revoke` é terminal. `Activate` após `Revoke` falha sem DML; `Suspend` segue
  reversível por `Activate`.
- O fixture hospedado verifica idempotência concorrente, recusa fora de
  `APP_ENV=homologation`, suspensão/reativação e locks contra DML do usuário
  PostgreSQL da aplicação. Playwright roda depois com o vínculo B ativo.
- Diagnóstico assinado verifica manifesto/editor, serviço já ativo e
  PostgreSQL TLS/schema junto às primitivas de TLS/autenticação/sessão Garnet.
  Não inicia nem para serviço; escreve somente chaves Garnet sintéticas e
  temporárias. Falhas não exibem detalhes de conexão.
- CI Windows também executa os gates integrados de backup e update/rollback
  sintéticos. Eles não provam SMB real, restauração física ou preservação de
  fila/caixa durante atualização real.

## Comandos preparados para a homologação

Em uma instalação isolada, use PowerShell 5.1 elevado e valores de
hash/thumbprint aprovados fora da própria instalação. Não calcule a aprovação
lendo apenas o arquivo instalado. A base pode ser o placeholder exato, a
identidade `Esterium Homologation Synthetic Company [SYNTHETIC-2CO-BASE-01]`
com CNPJ `00000000000272`, ou a identidade legada exata `Esterium Final
Laboratorio Ltda` / `Esterium Final` / `00000000000191` com o administrador
`final-admin@esterium.invalid`. A terceira opção só passa com recibo de
instalação protegido, manifest/publisher aprovados independentemente, serviço
ERP ativo verificado e base inicial limpa. Se a instalação legada tiver dados
comerciais, preserve-a e use uma cópia isolada de baseline limpa; não renomeie
empresa, apague dados ou execute SQL manual.

```powershell
$approvedManifestSHA256 = '<SHA-256 aprovado do manifesto do candidato>'
$trustedPublisherThumbprint = '<thumbprint aprovado de 40 caracteres hexadecimais>'
$tools = Join-Path $env:ProgramFiles 'EsteriumERP\tools'
$databaseURLFile = Join-Path $env:ProgramData 'Esterium\PostgresApplication\database-url.secret'
$dependencyCheck = Join-Path $tools 'check-esterium-installed-dependencies.ps1'
$fixtureTool = Join-Path $tools 'provision-esterium-homologation-fixture.ps1'
$provisioner = Join-Path $tools 'esterium-provision-homologation.exe'

& $dependencyCheck -ApprovedManifestSHA256 $approvedManifestSHA256 -TrustedPublisherThumbprint $trustedPublisherThumbprint
& $fixtureTool -DatabaseURLFile $databaseURLFile -ProvisionerExe $provisioner -TrustedPublisherThumbprint $trustedPublisherThumbprint -ApprovedManifestSHA256 $approvedManifestSHA256 -Mode Plan
```

O diagnóstico deve imprimir `PASS: signed live dependency diagnostic verified PostgreSQL TLS/schema and Garnet TLS/auth/session primitives; service state unchanged.` O probe grava somente chaves Garnet sintéticas com TTL curto. O `Plan` inicial deve imprimir `PLAN: two-company synthetic fixture is ready for homologation; no records changed.`; qualquer outra resposta encerra o procedimento sem Apply. O provisionador também recusa variáveis de ambiente `PG*`, overrides/duplicações na URL, host não loopback e TLS diferente de `verify-full` com CA local.

Depois de revisar o PLAN, crie a fixture. O script pede confirmação literal e
duas senhas distintas em prompts seguros; não as coloque em argumentos ou
arquivos:

```powershell
& $fixtureTool -DatabaseURLFile $databaseURLFile -ProvisionerExe $provisioner -TrustedPublisherThumbprint $trustedPublisherThumbprint -ApprovedManifestSHA256 $approvedManifestSHA256 -Mode Provision -Apply
& $fixtureTool -DatabaseURLFile $databaseURLFile -ProvisionerExe $provisioner -TrustedPublisherThumbprint $trustedPublisherThumbprint -ApprovedManifestSHA256 $approvedManifestSHA256 -Mode Plan
```

O segundo `Plan` deve imprimir `PLAN: synthetic fixture membership B is active; no records changed.` O provisionamento só aceita a base inicial limpa. As operações de lifecycle também exigem que não existam linhas comerciais além dos seis conjuntos de seed da fixture.

### Cenários da fixture sem descarte de dados

Prepare cópias isoladas independentes de uma mesma baseline aprovada, antes de
provisionar qualquer fixture. Não faça os cenários em sequência sobre a mesma
base, não restaure por cima da origem e não remova registros para reabilitar o
CLI.

1. **Lifecycle:** na cópia `lifecycle`, execute `Suspend`, `Activate`, `Revoke`
   nessa ordem. Depois de `Revoke`, execute `Activate` e confirme a recusa
   explícita `FAIL: revoked synthetic membership is terminal; no record was
   changed.` O `Plan` deve continuar `revoked`; não deve haver papel cashier
   reintroduzido. A suspensão continua reversível por ativação.
2. **Caixa aberto/fechado:** na cópia `cash`, abra uma sessão de caixa da
   membership B. `Suspend` e `Revoke` devem falhar com a recusa de caixa aberto
   sem mudar a sessão. Feche o caixa pela aplicação e salve os IDs/valores; a
   sessão encerrada permanece. Como o registro comercial continua no banco, o
   CLI passa a recusar lifecycle com conflito de fixture, sem reabertura ou
   exclusão do caixa.
3. **Venda sintética:** na cópia `sale`, registre uma venda não fiscal pela
   aplicação. Salve venda, pagamento, estoque e auditoria. Tentativas de
   `Suspend`/`Revoke` pelo CLI devem falhar por dados operacionais inesperados;
   compare os registros antes/depois e confirme preservação integral.
4. **Dados alheios:** em outra cópia, crie uma linha operacional de teste fora
   da fixture e confirme que `Plan` e Apply são recusados sem alterar essa linha.

Cada cópia exige aprovação e isolamento comprováveis. A restauração/clone físico
para essa matriz continua condicionada ao gate de backup/restauração #239. Até
existir esse alvo, os quatro cenários estão **PREPARED / NOT RUN**, não PASS.
Não use a base de vendas para lifecycle depois que ela contiver registros.

### Atualização assinada do bundle anterior para o candidato

Preencha os quatro pins por canal independente: manifesto e publisher instalados
e manifesto e publisher candidatos. Use bundles distintos; o gate PLAN verifica
backup local e cópia SMB externa, serviço parado, migrations sem downgrade e
helpers assinados. A assinatura/hash do candidato deve ser conferida antes do
PLAN e novamente pelo Apply. Os valores abaixo são placeholders, não aprovações:

```powershell
$installedDir = Join-Path $env:ProgramFiles 'EsteriumERP'
$candidateBundleDir = 'D:\ApprovedMedia\EsteriumERP-candidate'
$backupDir = 'D:\Esterium\Backups'
$externalBackupDir = '\\backup-host\esterium'
$oldManifestSHA256 = '<SHA-256 independente do bundle atualmente instalado>'
$oldPublisherThumbprint = '<publisher independente do bundle atualmente instalado>'
$candidateManifestSHA256 = '<SHA-256 independente do bundle candidato>'
$candidatePublisherThumbprint = '<publisher independente do bundle candidato>'
$oldTools = Join-Path $installedDir 'tools'
$candidateTools = Join-Path $candidateBundleDir 'tools'

& (Join-Path $oldTools 'check-esterium-signed-release.ps1') -BundleDir $installedDir -ExpectedManifestSHA256 $oldManifestSHA256 -ExpectedPublisherThumbprint $oldPublisherThumbprint
& (Join-Path $candidateTools 'check-esterium-signed-release.ps1') -BundleDir $candidateBundleDir -ExpectedManifestSHA256 $candidateManifestSHA256 -ExpectedPublisherThumbprint $candidatePublisherThumbprint
& (Join-Path $candidateTools 'check-esterium-backup-integrity.ps1') -BackupDir $backupDir -ExternalBackupDir $externalBackupDir
& (Join-Path $candidateTools 'plan-esterium-windows-upgrade.ps1') -InstalledDir $installedDir -CandidateBundleDir $candidateBundleDir -BackupDir $backupDir -ExternalBackupDir $externalBackupDir -ApprovedInstalledManifestSHA256 $oldManifestSHA256 -TrustedInstalledPublisherThumbprint $oldPublisherThumbprint
```

Revise todas as linhas do PLAN. Só com cada gate verde, serviço já parado,
backup íntegro local/SMB verificado e cópia externa preservada, aplique o
update apenas de arquivos da aplicação:

```powershell
& (Join-Path $candidateTools 'apply-esterium-app-update.ps1') -InstalledDir $installedDir -CandidateBundleDir $candidateBundleDir -BackupDir $backupDir -ExternalBackupDir $externalBackupDir -ApprovedManifestSHA256 $candidateManifestSHA256 -TrustedPublisherThumbprint $candidatePublisherThumbprint -ApprovedInstalledManifestSHA256 $oldManifestSHA256 -TrustedInstalledPublisherThumbprint $oldPublisherThumbprint -Apply
```

O Apply repete os gates antes da troca, exige migrations SQL idênticas e mantém
rollback. Não use o artefato sintético de CI como mídia de loja. Se qualquer
pin, assinatura, backup, migration ou estado de serviço divergir, não aplique;
preserve a instalação e os backups para revisão.

## Evidência física anterior e pendente

O registro local anterior em
`D:\ERP\evidencias\esterium-vm\final-057e9183-r46751389961\final-vm-remaining-gates-20261202.md`
observou instalação/bootstrap limpos, primeiro login/refresh, reinício
automático de serviços, inventário assinado, loopback, firewall, donos de
dependências e política estática. São observações históricas e parciais; não
foram repetidas nesta tarefa e não aprovam os 20 casos manuais.

Permanecem pendentes:

- **#239:** identidade de backup de privilégio mínimo, SMB autenticado em outro
  equipamento e restauração aprovada em alvo isolado. Não reutilizar credencial
  administrativa nem presumir que `NetworkService` herda sessão interativa.
- **#240:** retestar HTTPS após horário sincronizado e datas `NotBefore` válidas,
  CA confiável nos terminais, SAN/origem correta e revogação compatível. Não
  desabilitar TLS nem alterar relógio para forçar resultado.
- **#273:** causa raiz dos deadlines Garnet permanece desconhecida. Não aumentar
  timeout nem declarar correção sem reprodução e evidência sanitizada.
- **#270 e #8:** recurso de sessão/troca está integrado via #275, mas validação
  manual de memberships, RBAC, abas, sessão durável, caixa e fila offline segue
  com o owner; manter issues abertas até aceite.
- **Update/rollback:** o teste hospedado usa pacote sintético com executável
  diferente, migrations idênticas e backup temporário. Em máquina física ainda
  faltam aprovação independente da mídia, backup externo verificado e prova de
  fila/caixa preservadas antes/depois.
- Checklist completo, periféricos, rede LAN real e autorização fiscal seguem
  fora do aceite técnico. Nenhuma emissão SEFAZ foi feita ou autorizada.

Use o [handoff de validação multiempresa](multi-company-final-vm-validation.md)
para o checklist manual detalhado de 20 casos. Não reinstale, não altere banco
manualmente, não reutilize mídia do PR #275 e não marque READY enquanto os
gates físicos acima não tiverem evidência própria. O status atual é
**BLOCKED — NÃO PRONTO**.
