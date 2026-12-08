# Backup Windows workgroup — candidato de pré-validação

Histórico dos incrementos anteriores ao suporte operacional da #239. Para operação, use o [procedimento Windows workgroup](esterium-backup-workgroup-runbook.md). Os estados históricos abaixo documentam o que cada incremento provou à época.

Status: desenvolvimento, não aprovado para implantação. Base b82480c23951eead69f3c5a38c5726a4eaacbba9.

O modo padrão continua NetworkService (SID S-1-5-20), com o formato JSON existente. O runner aceita `-BackupAccountSid` para uma conta local dedicada apenas com `-CheckOnly`. A execução em modo dedicado é recusada antes de ler arquivos ou acessar PostgreSQL/SMB. Nenhuma alteração no agendador; o provisionador agora aceita o SID dedicado.

A pré-validação exige SID explícito de conta local habilitada, não embutida, sem associação direta a grupos locais diferentes de Users. Exige caminhos locais canônicos, verifica proprietário/ACL dos arquivos e ancestrais e rejeita reparse points. SYSTEM, Administradores e TrustedInstaller podem ser autoridades de caminhos protegidos; arquivos de configuração e senha continuam restritos a SYSTEM, Administradores e SID selecionado somente leitura. Ferramentas PostgreSQL do modo dedicado devem estar no diretório instalado PostgreSQL 16 em Program Files. O modo legado não recebe as novas verificações de caminhos neste incremento.

Limites: a verificação de grupo em pré-validação não é uma prova do token efetivo em tempo de execução. A validação positiva de conta dedicada real, ACL de todos os ancestrais, acesso sob o token de lote, integridade de ferramentas e ACLs de instalação deve ser demonstrada em Windows descartável elevado. Nenhuma identidade nova foi criada no host. Nenhuma autorização de rede concedida. O modo dedicado não deve ser utilizado no agendador até o próximo gate.

Próximos incrementos: validação positiva do provisionamento assinado em laboratório elevado; prova de identidade e restrições do token efetivo; autenticação SMB explícita por conta dedicada e logon de lote após logoff/reboot; registro inicialmente desabilitado com credencial gerenciada pelo Windows; testes positivos e negativos; validação do pacote assinado. Não persistir credenciais em JSON, argumentos, código ou logs. Não relaxar SMB/TLS, ACLs ou assinatura. A habilitação requer aceite independente.

## Incremento 2 - provisionamento por SID

O provisionador mantém o formato JSON e a identidade NetworkService por padrão. O parâmetro BackupAccountSid seleciona a ACL de leitura e execução do diretório de staging e a ACL de leitura do arquivo. Para o modo dedicado, o proprietário de ambos é Administradores. Apply exige elevação, assinatura e aprovação independente; o runner valida a configuração antes da publicação. O PGPASSFILE existente permanece intacto. O modo dedicado ainda recusa execução real. PLAN não cria arquivos. Dez testes locais de PLAN, identidade e recusa de aprovação inválida passaram antes da reinicialização; após a recuperação, AST e diff check passaram. Apply positivo e autenticação SMB continuam pendentes.

## Incremento 3 - diagnóstico de identidade em execução

O runner aceita CheckRuntimeIdentity somente junto de CheckOnly e SID dedicado. A sondagem isolada usa o token atual, exige SID esperado, rejeita administradores e logon interativo, exige grupo Batch e rejeita grupos não previstos. Ela retorna antes de acessar configuração, banco, SMB ou agendador. A execução real dedicada continua bloqueada. Sete testes locais de fronteira passaram, incluindo o token interativo real. Cinco cenários de rejeição foram adicionados ao CI existente. A prova positiva com token de lote, a inspeção completa de atributos de grupos (inclusive deny-only), privilégios do token e a verificação da conta local continuam pendentes; a sondagem não deve ser usada como autorização de execução. Nenhum serviço, tarefa ou conta foi criado.

## Incremento 4 - inspecao nativa do token

O diagnostico usa GetTokenInformation (TokenGroups e TokenPrivileges) e LookupPrivilegeName, com leitura de todos os grupos e privilegios, inclusive deny-only e privilegios desabilitados. Exige integridade media, Batch habilitado e lista fechada de grupos e privilegios. A lista preliminar preserva os cinco privilegios comuns do token local observado (SeChangeNotifyPrivilege, SeIncreaseWorkingSetPrivilege, SeTimeZonePrivilege, SeShutdownPrivilege, SeUndockPrivilege); deve ser revisada para a conta de backup real antes de liberar execucao. A leitura nativa real retornou 15 grupos e cinco privilegios e recusou corretamente o token interativo com grupo administrativo deny-only. Dez cenarios sinteticos passaram (um positivo e nove negativos), alem da comparacao de inventario nativo com grupos gerenciados. AST e diff check passaram. A suite CI completa e o teste positivo Batch real ainda nao foram executados. Nenhuma autorizacao de runtime e concedida por este diagnostico; nenhuma conta, credencial, tarefa, SMB ou banco foi alterado. A VM permanece desligada; zero eventos stornvme 129 desde o reboot nas verificacoes desta etapa.

## Incremento 5 - gate real Batch em CI hospedado

Teste test-esterium-backup-real-batch-ci.ps1 restrito a runner Windows GitHub-hosted descartavel e elevado. Conta local aleatoria sem grupos privilegiados, segredo em memoria, tarefa sem gatilho registrada desabilitada com Password e Limited, conferida antes de iniciar manualmente somente o diagnostico de identidade. Resultado sanitizado, cleanup de tarefa, conta e arquivos em finally. Nao acessa banco, SMB ou instalacao ERP. Job isolado local-backup-real-batch-identity, timeout de cinco minutos e permissao contents:read. AST, guarda de host e disponibilidade do conjunto de parametros InputObject/User/Password confirmadas localmente. Resultado positivo real ainda pendente. A lista de grupos e privilegios nao deve ser ampliada sem evidencia e revisao. Nenhuma conta ou tarefa criada no host.

## Incremento 6 - diagnostico de arranque da tarefa Batch

CI 46303228117, job 141472649388, head fdd17c25: registro Disabled/Password/Limited PASS; nenhuma execucao confirmada, LastTaskResult 267011 (0x41303). Gate sintetico de backup e configuracao PASS. O teste agora verifica LogonUser Batch (tipo 4) com o segredo temporario antes de libera-lo, registra apenas codigo Win32, confere Enabled e AllowDemandStart, coleta IDs/codigos de eventos do canal TaskScheduler/Operational exclusivos da tarefa e restaura o estado do canal no cleanup. Condicoes de bateria ajustadas apenas na tarefa descartavel. Sem concessao de direitos, alteracao da politica do ERP ou execucao dedicada real. AST e guarda do host PASS; resultado hospedado desta revisao pendente. PR 243 segue draft com falhas preexistentes complete-first-install-lab (zip) e oss-component-gate.

## Incremento 7 - direito Batch explicito no fixture

CI 46303601745, job 141473912012: LogonUser tipo 4 retornou 1385 (ERROR_LOGON_TYPE_NOT_GRANTED); tarefa desabilitada, evento 106 e sem execucao. Fixture hospedado agora concede apenas SeBatchLogonRight ao SID temporario via LSA, recusa deny explicito, verifica a concessao e revoga o direito antes de excluir a conta, inclusive em falha. Nenhum grupo ou politica geral alterado; host fisico continua bloqueado. Compilacao do helper e AST PASS, sem executar alteracao de direitos localmente. Novo CI pendente. PR 243 job 141449712811 falha ao iniciar EsteriumERP em activate-esterium-local-first-install.ps1:79, variante ZIP; oss-component-gate job 141455234370 falha por FULL_INSTALL incompleto. Causa raiz da falha de servico ainda desconhecida; nao repetir Apply em ambiente real.

## Incremento 8 - inventario sanitizado do token Batch real

CI 46303874239 job 141474790793 head 94ad87ca: direito Batch concedido, LogonUser 0, registro Disabled/Password/Limited, eventos 100 e 200 confirmam inicio, tarefa retornou 1 por grupo Windows inesperado; direito revogado. O wrapper descartavel agora captura inventario nativo do proprio processo antes da politica existente, registra somente SID classes/flags e nomes canonicos de privilegios; limita formato, tamanho e rejeita reparse point no arquivo de diagnostico. Nenhuma lista de permissoes ampliada. AST principal e wrapper, guarda do host e diff check PASS; novo resultado hospedado pendente. ZIP PR243: propriedade dos listeners PostgreSQL e Garnet passou antes de Start-Service EsteriumERP falhar. Evidencia browser ZIP nao foi criada; logs existentes nao demonstram causa raiz. Checkout destacado D:/ERP-G3-AB-20261129 possui seis arquivos modificados preexistentes e foi preservado; diagnostico adicional ZIP deve usar branch isolada, sem repetir Apply real.

## Incremento 9 - politica baseada no token Batch observado

CI 46304497771 job 141476717074 head 8f297f9a: 12 grupos e dois privilegios observados. RID 513 e S-1-2-1 ausentes na lista anterior; Microsoft MS-DTYP e artigo Logging on a user account fails documentam essas classes de SID. RID 513 autorizado apenas sob a autoridade do SID aprovado, sem wildcard de dominio. Console Logon nao substitui Batch; Local Account habilitado obrigatorio e grupos interativo/remoto/rede/servico recusados. A politica nativa unica preserva inspecao deny-only. Privilegios reduzidos a SeChangeNotifyPrivilege e SeIncreaseWorkingSetPrivilege, conforme evidencia real; demais recusados, inclusive desabilitados. AST, inventario nativo e 16 cenarios sinteticos PASS. Novo teste positivo real ainda pendente. Execucao dedicada continua bloqueada; sem alteracoes no host ou producao.

## Incremento 10 - plano de registro dedicado e recibo Batch real

CI 46304852147 job 141477820402 head dd7b1409: identidade Batch real PASS, logon nativo 0, token de 12 grupos e dois privilegios, tarefa descartavel executada e removida, direito revogado. Este gate nao valida ACLs de configuracao, banco, SMB ou registro produtivo. O registrador agora aceita BackupAccountSid mantendo NetworkService padrao; modo dedicado exige SID nao embutido, caminhos locais canonicos e preflight completo antes de emitir plano Password/Limited/desabilitado. Apply dedicado e fixture unsigned dedicado sao recusados antes de I/O, inclusive com hashes fornecidos. Nao cria tarefa nem recebe senha. AST e sete rejeicoes locais PASS; paridade explicita do plano legado incorporada ao CI, ainda nao executada nesta revisao. Validador positivo de configuracao protegida e SMB seguem pendentes. PR245 diagnostico ZIP isolado, sem alteracao na base PR243.

## Incremento 11 - prova real de acesso a inputs protegidos

CI 46304852147 head dd7b1409 concluiu success 21/21. O fixture hospedado agora cria tres arquivos sinteticos protegidos com owner Administradores e ACL explicita de leitura para o SID dedicado; sob o token Batch real testa abertura para leitura, recusa abertura para escrita nos tres e recusa criacao de arquivo no diretorio protegido. O controlador valida o resultado limitado e hashes SHA-256 originais. AST principal e wrapper, guarda do host e diff check PASS; ensaio real novo pendente. Esta prova nao substitui CheckOnly completo, provisionamento Apply assinado, autenticacao PostgreSQL/TLS ou SMB. Nao altera o host. A etapa ZIP do PR245 segue em execucao.

## Incremento 12 - CheckOnly positivo e PLAN com conta dedicada

CI 46306090341 head 0d085552 job 141481627972 PASS: tres leituras, quatro escritas recusadas, SHA-256 preservado e cleanup completo. Job 141481628075 integridade PASS. Novo fixture exercita CheckOnly administrativo completo e PLAN de registro com SID real, arquivos protegidos e layout PostgreSQL 16 sintetico via ProgramFiles apenas no processo de teste, restaurado em finally. Recusa leitor Users no pgpass e restaura ACL original; nenhum arquivo de arquivo morto ou tarefa de producao deve ser criado. Binarios inexecutaveis sinteticos; nao comprova instalacao real, Apply assinado ou conectividade. AST, guarda do host e diff check PASS; novo ensaio hospedado ainda pendente. Commit mantido local enquanto CI anterior nao termina. PR245 lab ZIP e EDB ainda em execucao.

## Gate seguinte - provisionamento assinado e limites do piloto

Plano de aceitacao, ainda nao executado. Reutilizar o laboratorio completo Windows GitHub-hosted que ja verifica a assinatura Authenticode do bundle, com certificado efemero do laboratorio; nao usar o fixture de assinatura nao confiavel de test-esterium-signed-release-positive-ci.ps1 para aprovar Apply. Nenhuma excecao de assinatura nova. Certificado comercial e aprovacao independente de producao continuam fora deste ensaio.

1. Partir de uma instalacao descartavel aprovada, registrar SHA do manifesto e thumbprint da identidade efemera previamente gerada pelo controlador. Conferir bundle e scripts instalados antes de qualquer Apply; recusar manifesto, editor ou helper divergente. Nao reutilizar uma instalacao parcial.
2. Criar conta local dedicada efemera sem grupos administrativos, com direito Batch apenas para o SID esperado. Usar o gate de identidade ja aprovado; segredo somente em memoria e armazenado pelo Task Scheduler. Nao liberar runtime dedicado.
3. Criar inputs sinteticos separados do bundle, com owner Administradores e ACL restrita. Usar caminho real dos binarios PostgreSQL 16 instalados, sem substituir ProgramFiles nem invocar pg_dump. Nao reaproveitar ou modificar o pgpass de uma instalacao existente. Confirmar inexistencia de BackupConfig e preservar hash dos inputs.
4. Executar PLAN e testes de recusa com digest/editor divergentes; exigir ausencia de BackupConfig, staging residual e tarefa. Executar Apply valido do provisionador a partir de tools instalado, sem alterar a politica de assinatura. Conferir publicacao atomica, owner, ACL, JSON, paths e hashes; rejeitar reaplicacao sem substituir o arquivo publicado.
5. Executar CheckOnly completo administrativo e leitura dos inputs sob token Batch real; recusar escrita, mudanca de ACL e substituicao. Validar que nenhum arquivo de backup, tarefa de producao, conexao PostgreSQL ou SMB foi criado. Remover apenas os recursos exclusivos do laboratorio, com recibo de cleanup.
6. Separar gate operacional posterior: credencial SMB dedicada em dois computadores distintos, share e ACL NTFS restritos, sem Guest, sem senha em argumento ou log. Validar identidade efetiva do servidor, criacao/leitura/hash e exclusao de arquivo sentinela em pasta aprovada, depois de logoff/reboot. Nao considerar loopback, unidade mapeada interativa ou S4U prova de autenticacao remota. Nenhuma concessao de acesso ao host fisico sem aprovacao especifica.

Bloqueios antes de liberar registro Apply e runtime: CheckOnly positivo real, provisionamento assinado positivo, politica de caminho/ACL incluindo destino local e cadeia dos executaveis revisada, piloto SMB e revisao independente. Nao confundir o teste de leitura de arquivos sinteticos com prova de conexao de banco, nem o restore isolado anterior com homologacao operacional completa. Registrar evidencias por SHA e ambiente, sem imprimir segredos.
## Incremento 13 - ensaio de provisionamento assinado instalado

CI 46307059787 job 141484708494 PASS: CheckOnly completo e PLAN com SID real, rejeicao de leitor proibido, ACL restaurada, token Batch e cleanup. Novo modo SignedInstalledProvisioning do fixture limitado ao lab hospedado completo, usa manifesto e editor efemero do controlador, provisionador assinado instalado e caminho PostgreSQL 16 real. Testa PLAN, recusa hash/editor falsos, Apply com publicacao protegida, CheckOnly, recusa de reaplicacao, hashes de inputs, ausencia de staging/archives/tarefa produtiva. O token Batch testa leitura e recusa escrita da configuracao publicada; cleanup remove somente arquivo e diretorio exclusivos do fixture, sem remover dados reais. Integrado apos Wait-ERPReady em ambas variantes EDB/ZIP, via Windows PowerShell. AST principal/embedded wrapper/lab, guardas do host e diff check PASS apos correcao de erro sintatico da edicao inicial. Ensaio hospedado ainda nao executado; inputs sinteticos, sem acesso PostgreSQL ou SMB, sem aprovacao comercial. Mantido local ate CI anterior concluir.

## Incremento 14 - politica lexical de destinos dedicados

CI 46307944085 job 141487510864 PASS no head 34ae88e2: CheckOnly, PLAN, ACLs efetivas e token Batch sem regressao. Lab assinado 46307944083 EDB/ZIP em execucao. Auditoria identificou que o destino local poderia sobrepor config, pgpass, CA, ferramentas ou diretorios de sistema/temporarios; nova verificacao lexical exclusiva do modo dedicado recusa sobreposicao em ambas direcoes e caminhos UNC ambiguos, loopback textual e nome local. 14 casos sinteticos (2 positivos e 12 negativos), AST e diff check PASS. Nao prova identidade remota via DNS/SMB nem ACL/reparse/identidade fisica do destino local; esses gates permanecem obrigatorios. Runtime dedicado e registro Apply continuam bloqueados; modo legado inalterado. Commit local para preservar CIs atuais.

## Incremento 15 - comissionamento fisico inicial do destino local

Novo CheckArchiveDirectory exclusivamente dedicado e CheckOnly, incompativel com CheckRuntimeIdentity, sem habilitar runtime. Exige diretorio local existente vazio sem reparse, cadeia de pais protegida, owner SYSTEM/Administradores e ACL explicita protegida, apenas SIDs confiaveis e SID aprovado. Direitos do SID dedicado: ReadAndExecute + WriteData na raiz (sem delete da raiz, sem ChangePermissions/TakeOwnership), Modify herdado apenas por arquivos. Recusa deny ACEs, leitores extras e heranca ambigua. Fixture hospedado cria apenas diretorio descartavel apos os gates sem escrita, testa ACL positiva, injeta leitor Users e testa recusa/restauracao. AST de ambos scripts, tres recusas antecipadas, guarda do host, construcao de ACEs e mascara em memoria e diff check PASS. Novo ensaio real pendente; nao prova comportamento efetivo de criacao/renomeacao/exclusao de arquivos sob token Batch, nem inventario de arquivos existentes, hardlinks, corridas ou runtime. CI 46307944085 segue 18/21 e Setup 46307944083 EDB/ZIP em andamento. Commit local para nao cancelar evidencias.

## Incremento 16 - ACLs por SID nativo e diagnostico de provisionamento

CI 46307944085 head 34ae88e2 concluiu success 21/21. Setup 46307944083 jobs 141487509721 (EDB) e 141487509791 (ZIP) falharam apos instalacao inicial assinada e CheckOnly sintetico aprovados, com Exception calling Translate: Some or all identity references could not be translated. Direito Batch revogado. A origem exata da traducao nao estava no log; candidato passa a ler owner e ACEs diretamente como SecurityIdentifier, sem resolucao de nomes, mantendo as listas de SIDs e mascaras existentes. Identidade desconhecida continua nao confiavel. Diagnostico adicional registra etapa e basename/linha da pilha, sem argumentos. AST dos tres scripts, teste em memoria de SID nao resolvivel e diff check PASS. Causa raiz ainda nao demonstrada; novo lab necessario. Nenhum Apply no host; teste efetivo de escrita em arquivos de archive adiado para tratar falha do provisionador. CI anterior de empacotamento ainda em andamento; preservar ate concluir.

## Incremento 17 - operacoes efetivas no archive descartavel

CI 46309836808 head 36fccfd2 job 141493492661 PASS: CheckOnly, PLAN, comissionamento inicial com ACL real, rejeicao de leitor indevido e restauracao da ACL; Batch real e integridade dos inputs preservados. Novo ensaio sob o mesmo token Batch testa CreateNew, gravacao e flush, leitura/hash, rename, substituicao de status, exclusividade do lock (Win32 32), remocao dos sentinelas, recusa criacao de subdiretorio e recusa exclusao do diretorio vazio descartavel. Controlador confere marcador limitado, raiz vazia e SDDL inalterado. AST principal/wrapper, guarda do host e diff check PASS. Ensaio real novo pendente; nao comprova imutabilidade dos arquivos criados pelo proprio usuario, durabilidade transacional de status, hardlinks, concorrencia entre processos, PostgreSQL ou SMB. Nenhum dump real e criado. Setup 46309836931 EDB/ZIP ainda em execucao; commit local ate ambos workflows concluirem. Host com dois resets NVMe desde boot, sem builds ou VM.

## Incremento 18 - diagnostico limitado de operacoes do archive

Head 36fccfd2: CI 46309836808 success 21/21; Setup 46309836931 success (6 aprovados, 4 skips), EDB/ZIP provisionamento assinado com entradas sinteticas e Batch read-only aprovados. Head 6e0c8bfc: CI 46311634063 job 141499114735 falhou apos CheckOnly e comissionamento ACL, resultado generico Unexpected probe failure e scheduler code 1. Operacao exata desconhecida. Novo diagnostico do wrapper registra somente etapa fixa, classe limitada e codigo numerico; controlador valida tamanho, reparse e formato antes de relatar. Nao altera ACL, politica de token ou operacoes testadas. AST principal/wrapper, guarda do host e diff check PASS. Nao constitui correcao da causa operacional. Setup 46311634057 ainda em execucao; preservar os CIs anteriores antes de publicar.

## Incremento 19 - recusa nativa da exclusao da raiz

CI geral 46311634063 concluiu 20/21, falha exclusiva do fixture Batch; ZIP assinado 46311634057 confirmou provisionamento antes de falhar no fixture operacional. Diagnostico isolado 46312362505 job 141501441227, head 8d688315, localizou archive-root-denial kind=io code=5664. Todas as operacoes anteriores do wrapper chegaram ao proximo estagio, inclusive recusa de subdiretorio. IOException generica da API .NET nao demonstra acesso negado. Novo teste chama RemoveDirectoryW exclusivamente na raiz vazia descartavel e exige codigo Win32 5 e raiz preservada, sem mudar ACL. AST principal/wrapper, guarda do host e diff check PASS. Causa e correcao ainda dependem do novo ensaio isolado. Workflow temporario nao integra PR principal.

## Incremento 20 - evidencia operacional e proximo gate de registro

Diagnostico isolado 46312714871 job 141502538514, head 2e093b4d:
PASS de todas as operacoes do archive sob token Batch real, incluindo recusa
nativa Win32 5 na exclusao da raiz, recusa de subdiretorio, diretorio vazio,
SDDL preservado, inputs protegidos e revogacao do direito Batch. O blob do
script e 739637cccd33d9c0ce774b4c4714c69905c1d13a, igual ao candidato 01c8487e.
O teste nao executou PostgreSQL nem SMB. Candidato anterior 6e0c8bfc: CI
46311634063 20/21; EDB e ZIP confirmaram provisionamento mas falharam no
teste antigo da raiz. Setup integrado ainda em andamento na consulta.
O workflow isolado e auxiliar e nao deve ser incorporado ao produto.

### Gate seguinte: registro assinado, inicialmente desativado

A seguir, demonstrar em laboratorio hospedado descartavel, sem habilitar
execucao dedicada de backup:

1. Preflight: validar bundle instalado por manifest SHA-256 e publisher
   independentes, configuracao protegida, SID local explicito e comissionamento
   do archive. Recusar tarefa existente e caminhos ambiguos; nenhuma mudanca
   de ACL ou de direitos de logon no host real.
2. Separar o teste de registro diario desativado do teste manual Batch:
   registrar tarefa descartavel com trigger diario, Password, Limited,
   IgnoreNew, StartWhenAvailable e limite de tres horas. Nao habilitar nem
   iniciar essa tarefa. O ensaio Batch existente usa outra tarefa manual.
3. Credencial fornecida em memoria pelo controlador descartavel, nunca em
   argumentos nativos, XML exportado, config, stdout ou logs. No produto,
   exigir fluxo administrativo explicito de credencial e consentimento;
   nao buscar senha do usuario nem alterar politica automaticamente.
4. Readback: SID efetivo, tipo de logon, nivel, estado desativado e
   Settings.Enabled false, uma acao e um trigger, executavel absoluto de
   Windows PowerShell, argumentos somente com paths protegidos e SID,
   horario correto e settings conforme definidos. Confirmar ausencia de
   senha e de argumentos extras; verificar que tarefa nao executou.
5. Negativos: digest/editor incorretos, SID divergente, conta nao aprovada,
   archive nao comissionado, tentativa de substituir tarefa existente.
   Nenhum negativo deve criar tarefa ou modificar definicao anterior.
6. Limpeza: remover somente a tarefa unica criada pelo fixture, verificar
   ausencia, revogar somente o direito Batch concedido ao SID descartavel e
   remover conta/arquivos do fixture. Nao publicar um mecanismo que altere
   identidade ou permissao de uma tarefa existente.
7. Somente depois da prova hospedada assinada e revisao, considerar Apply
   dedicado desativado. A ativacao e o runtime de backup permanecem
   bloqueados ate prova SMB entre dois computadores reais, privilegios
   PostgreSQL/TLS e restauracao operacional. Nao tratar a conta local,
   a prova Batch ou o provisionamento como prova de autenticacao SMB.

Este e um plano de aceite, nao uma afirmacao de que o registro dedicado
de producao foi implementado ou aprovado.

## Incremento 21 - fixture diario desativado

Publicado head 5222b7a5 apos fechamento do Setup anterior. Ensaio separado de registro diario descartavel antes da execucao manual Batch: Password/Limited, disabled, uma acao, trigger diario 02:00, IgnoreNew, StartWhenAvailable, limite 3h, readback SID/acao/trigger/settings/LastRunTime; remove sem habilitar ou iniciar. No lab assinado utiliza runner instalado, config publicada e CheckArchiveDirectory assinado. No isolado usa runner sintetico protegido. Credencial aleatoria em memoria, nenhuma senha na acao. Limpeza em finally limitada ao nome unico. AST principal/wrapper, guarda do host e diff check PASS; runtime pendente. Nao altera registrador de producao nem desbloqueia backup ou SMB. Negativos especificos do registrador assinado ainda pendentes.

## Incremento 22 - evidencia de registro diario e negativos do PLAN instalado

Isolado 46313736588 job 141505746535 head 92f3f9fb, blob
3ff0a12ec1cddaadc11f2e69e8960c9dc5c0eafe: PASS registro diario
desativado, readback, remocao sem executar, operacoes do archive e
revogacao Batch. CI principal 46313619212 job 141505378934:
PASS archive corrigido. Ambos com entradas sinteticas, sem banco/SMB.
Acrescentado ao fixture assinado o PLAN do registrador realmente instalado,
recusa Apply ainda bloqueado, SID invalido, arquivo inexistente e horario
invalido; confirmar ausencia de tarefa de producao e hash inalterado.
AST, guarda do host, diff check PASS. Negativos assinados ainda nao executados.
Nao habilita Apply nem prova rejeicao de substituicao concorrente.

## Incremento 23 - candidato de registro assinado create-only

Head 6e6645e9: CI 46316507815 21/21 e Setup 46316507734 6 aprovados/4 skips; labs ZIP 141514497803 e EDB 141514497834 confirmaram PLAN instalado, Apply bloqueado, negativos, registro diario separado e archive. Candidato novo: Apply dedicado somente em full-install CI assinado descartavel, opt-in RegisterDisabledDedicated e PSCredential em memoria. Preflight bundle, archive, SID/conta e LogonUser Batch; sem conceder direitos no registrador. API Schedule.Service RegisterTaskDefinition flags 0x32 (CREATE, DONT_ADD_PRINCIPAL_ACE, IGNORE_REGISTRATION_TRIGGERS), disabled, Password/Limited, ACL protegida SYSTEM/Administrators, readback de definicao e ACL. Fixture assinado testa falsas aprovacoes, credencial com nome divergente, criacao, estado/LastRunTime, repeticao e XML inalterado, limpeza; nenhum backup ou SMB. AST dos dois scripts, guardas do host e diff check aprovados; COM/readback e negativos precisam de CI. Guardas de ambiente sao controle de escopo e nao fronteira de seguranca; assinatura e aprovacao continuam obrigatorias. Nao autoriza registro fisico, ativacao, runtime ou SMB. Referencia Microsoft: https://learn.microsoft.com/en-us/windows/win32/taskschd/taskfolder-registertaskdefinition. NVMe: 5 resets desde boot, tres novos; manter testes pesados hospedados.

## Incremento 24 - registro assinado aprovado e observador SMB

Head 3158447a: CI 46319996582 21/21; Setup 46319996672 6 aprovados/4
skips; EDB 141525646345 e ZIP 141525646556 PASS create-only assinado,
recusa aprovacoes/credencial divergente/repeticao, disabled e cleanup.
Registro ainda restrito ao full-install CI; runtime dedicado bloqueado.
Novo observador local do servidor e runbook de piloto: correlacao de
handle/sessao, conta e cliente esperados, SMB 3.x criptografado; AST e dez
casos sinteticos PASS, sem executar cmdlets SMB. Teste incluido no CI
externo. Nao prova ACL, escrita, persistencia ou hardware distintos; cliente
de piloto e autorizacao dos dois equipamentos ainda pendentes. Host sem
novos resets desde ultima consulta (5 desde boot).

## Incremento 25 - cliente candidato do piloto SMB

Cliente fora do bundle, opt-in explicito ExecutePilot, nome do cliente
local e servidor distinto, share/nonce restritos, runner instalado com
SHA-256 e publisher aprovados, identidade Batch via CheckRuntimeIdentity.
CreateNew + DeleteOnClose em um unico handle, payload inerte limitado,
flush/readback SHA-256, janela de observacao e recusa de sucesso sem
FileNotFound apos fechamento. Sem mapeamento ou senha, sem banco.
Treze casos sinteticos de caminho/hash/limites/guarda PASS; observador
servidor dez casos PASS. CI externo inclui ambos. Nao prova autenticacao
real, reabertura independente, persistencia, ACL ou hardware distintos.
Possivel incompatibilidade de metadados Get-Item com DeleteOnClose
durante a observacao deve ser tratada no piloto sem aceitar falha como
sucesso. Referencias Microsoft: FileOptions e MSFT_SmbOpenFile.
Nenhum acesso UNC, alteracao de ACL/conta ou reboot no host.

## Incremento 26 - preflight de ACL do servidor SMB

Head e468c6fa: job 141539457332 em CI 46324317922 PASS helper externo
e 23 casos sinteticos cliente/servidor. Novo PreflightOnly do observador
verifica ACL do share por SID, Change exclusivo do SID aprovado, Full
Administradores, SYSTEM opcional, nenhuma outra identidade/deny/duplicata;
raiz NTFS owner confiavel, DACL protegida, ACEs exatas de administracao,
criacao de arquivos e Modify herdavel apenas por arquivos. Pasta vazia
no preflight; ACL revalidada na observacao. 14 casos sinteticos novos,
37 total, AST e diff check PASS. Sem consulta SMB real, ACL alterada,
autenticacao, teste de ancestrais efetivos ou imutabilidade. Referencia:
https://learn.microsoft.com/powershell/module/smbshare/get-smbshareaccess.
Commit local para preservar os CIs em andamento.

## Incremento 27 - protecao da cadeia de ancestrais SMB

Novo gate conservador de owner e ACE aplicavel em cada ancestral, incluindo direitos genericos, exclusao de filhos, alteracao ACL/owner e atributos. Treze novos casos sinteticos PASS (3 positivos e 10 negativos); total 50 casos locais. Sem SMB ou alteracao ACL. Nao e calculo de acesso efetivo nem prova de hardware distinto/persistencia. CI 46324317922 e Setup 46324317976 ainda em execucao na consulta. Commits locais preservados; sem novos resets NVMe (5 desde boot).

## Incremento 28 - publicacao externa em caminhos exatos

Head d6dfa213: CI 46326267902 job 141545685887 PASS 50 casos sinteticos SMB e helper externo; CI geral 20/21 e Setup 46326267884 ainda em andamento na consulta. Auditoria do helper encontrou checagem inicial limitada a Leaf e Move-Item com semantica de diretorio existente. Candidato recusa qualquer entrada nos dois destinos, usa File.Move de dois argumentos sem overwrite para ambas publicacoes e rele o sidecar final. Quatro colisoes de arquivo/diretorio em dump/sidecar e uma prova de semantica nativa acrescentadas. AST e diff check PASS; testes com arquivos reservados ao CI hospedado. Nao garante publicacao atomica do par, durabilidade, integridade contra escritor concorrente ou autenticacao SMB. Falha entre renames pode deixar dump isolado: preservar, nao sobrescrever nem remover automaticamente. Runtime dedicado permanece bloqueado. Commit local ate conclusao dos workflows atuais; nenhum backup real acessado.
