# Backup Esterium em Windows workgroup (#239)

Procedimento para homologação. A VM Windows executa o ERP e o Agendador. O PC principal recebe a cópia por SMB criptografado. Os testes em runner descartável e a validação do pacote assinado são evidências técnicas. Aceite deste ambiente depende de execução pelo responsável nos dois Windows e de restauração isolada. VM e PC no mesmo equipamento físico não constituem dois domínios independentes de falha.

## 1. Registrar aprovação e separar identidades

- Anotar SHA do candidato, run, ID/digest do artefato, SHA-256 do manifesto, thumbprint do publicador de laboratório e autorização. Obter os pins por canal independente. No servidor ERP, conferir o pacote instalado com `tools/check-esterium-signed-release.ps1 -BundleDir <diretório> -ExpectedManifestSHA256 <SHA-256 aprovado> -ExpectedPublisherThumbprint <thumbprint aprovado>`. A cadeia VM-LAB previamente aprovada precisa ser válida no contexto da máquina de laboratório, inclusive para a conta Batch. Aprovação apenas no perfil interativo não basta. Se for atualizar uma instalação, seguir o procedimento assinado do [handoff da Foundation](handoff/foundation-final-acceptance.md). Se faltarem os backups exigidos pelo gate de atualização, preservar a instalação e preparar um laboratório isolado por procedimento autorizado.
- Separar três identidades. A conta local **da VM** executa a tarefa. A conta local **do PC** recebe arquivos no compartilhamento. O papel PostgreSQL **`esterium_backup`** lê a base local `esterium`. Registrar os dois SIDs Windows e o nome/porta do banco em evidência restrita. As contas Windows são locais e distintas por SID, mas usam **o mesmo nome e a mesma senha exclusiva do par** para autenticação workgroup. O segredo PostgreSQL é independente.
- Na VM, usar conta local dedicada habilitada, não embutida, somente no grupo local Users (`S-1-5-32-545`). Na Política de Segurança Local, conferir `Log on as a batch job` para o SID e ausência de negação efetiva. Não conceder administrador. Usar tarefa `Password/Limited`, capaz de executar sem usuário conectado. S4U e sessão interativa não servem para esta prova.
- No PC, o proprietário disponibiliza por procedimento próprio conta local padrão e pasta SMB dedicada à homologação. A sessão deve autenticar como `PC\<nome da conta pareada>`, com `Change` no compartilhamento e sem grupos privilegiados. Administradores/SYSTEM mantêm a administração. Recusar Guest, acesso anônimo e permissões genéricas. Preservar as políticas de rede e autenticação existentes. Se o par não puder autenticar sob essas políticas, parar.

## 2. Conferir destino e credenciais

- Usar a raiz `\\PC-NAME\Share`, com o nome NetBIOS aprovado do PC, sem IP, FQDN, alias, DFS, subdiretório, compartilhamento administrativo, unidade existente ou loopback. Confirmar, no PC, nome, raiz, ACL NTFS, `EncryptData` e SMB 3.x. A raiz deve ser física, com cadeia de ancestrais protegida, owner SYSTEM/Administradores e DACL protegida. Conta SMB recebe `ReadAndExecute` + `WriteData` na raiz e `Modify` herdável só por arquivos. Administradores e SYSTEM têm controle total herdável.
- O operador do PC pode reutilizar o [preflight e observador SMB](esterium-smb-pilot-runbook.md) para corroborar permissões e sessões do piloto. Eles devem ser obtidos do SHA revisado separadamente se fora do pacote. Para o backup real, correlacionar execução no Agendador e sessão/handle vistos pelo PC com origem esperada, conta SMB e criptografia. Durante transferência, `Get-SmbOpenFile` no PC informa `Encrypted`; `Get-SmbSession` informa dialeto e cliente autenticado. Registrar apenas o necessário. SMB criptografado protege o trânsito. Retenção, cópia independente protegida contra exclusão e criptografia em repouso exigem configuração própria no destino.
- A senha Windows é dada ao Agendador em memória por `Get-Credential`. O token Batch negocia SMB com as credenciais do par. O runner exige mapeamento próprio da sessão, sem letra e sem persistência, com criptografia obrigatória. Confere a credencial do mapeamento e o protocolo do diretório por APIs nativas que não exigem elevar a conta Batch. Destino offline, loopback, DFS ou sem criptografia é recusado. Se Windows não oferecer `New-SmbMapping` com `RequirePrivacy`, parar. Não usar `cmdkey`, Credential Manager, sessões ou mapeamentos pré-existentes como fonte da autenticação. A senha PostgreSQL fica no `pgpass` protegido. Nenhuma senha em argumentos, variáveis de ambiente, JSON, XML, transcrição, evidência ou área compartilhada. [Requisitos SMB do Windows](https://learn.microsoft.com/en-us/windows-server/storage/file-server/smb-interception-defense#require-smb-encryption-or-signing-when-connecting-to-smb-shares)

## 3. Preparar PostgreSQL e diretórios da VM

Use Windows PowerShell 5.1 de 64 bits. Substitua caminhos e identidades de exemplo pelos aprovados.

```powershell
$install = Join-Path $env:ProgramFiles 'EsteriumERP'
$tools = Join-Path $install 'tools'
$bin = Join-Path $env:ProgramFiles 'PostgreSQL\16\bin'
$base = Join-Path $env:ProgramData 'Esterium'
$backupDir = Join-Path $base 'Backup\archives'
$config = Join-Path $base 'BackupConfig\backup-config.json'
$passwordFile = Join-Path $base 'BackupSecrets\pgpass.secret'
$rootCA = '<CA PostgreSQL instalada aprovada>'
$external = '\\PC\esterium-backup-lab'
$backupUser = '<conta local dedicada na VM>'
$sid = (Get-LocalUser -Name $backupUser -ErrorAction Stop).SID.Value
$manifest = '<SHA-256 aprovado por canal independente>'
$publisher = '<thumbprint do publicador aprovado por canal independente>'
```

1. Conferir configuração e identidade efetiva do PostgreSQL instalado. O endpoint padrão é `localhost:5432`, base `esterium`, TLS `verify-full`, CA instalada e SCRAM. A política PostgreSQL existente aceita SCRAM apenas por TLS em loopback. Não abrir porto para a rede ou mudar HBA/CA para passar um teste. Se a instância divergir do endpoint suportado ou do pacote, parar.
2. Em sessão administrativa local autorizada, verificar pacote e executar `tools/stage-esterium-postgres-backup-role.sql` pelo `psql` aprovado, com `-X`, `-v ON_ERROR_STOP=1` e TLS `verify-full`. O resultado é `NOLOGIN`, com leitura limitada e grants padrão para futuros objetos suportados. Se o papel existir, revisar suas permissões efetivas antes de qualquer mudança. Não sobrescrever papel existente.

   ```powershell
   Get-ChildItem Env:PG* | Remove-Item
   $env:PGSSLMODE = 'verify-full'
   $env:PGSSLROOTCERT = $rootCA
   & (Join-Path $bin 'psql.exe') -X -W -h localhost -p 5432 -U postgres -d esterium `
     -v ON_ERROR_STOP=1 -f (Join-Path $tools 'stage-esterium-postgres-backup-role.sql')
   if ($LASTEXITCODE -ne 0) { throw 'Staging do papel de backup recusado.' }
   ```

3. Abrir `psql` em modo interativo com os mesmos parâmetros da sessão local TLS, omitindo `-f`. Confirmar `SHOW password_encryption` igual a `scram-sha-256`. Usar `\password esterium_backup` para definir senha por prompt sem eco. Usar um segredo exclusivo. Preparar o `pgpass` em diretório já protegido, com única entrada `localhost:5432:esterium:esterium_backup:<senha>` e escape libpq para `:` e `\`. Usar editor seguro, sem histórico, sem cópias temporárias públicas e sem BOM. Apenas SYSTEM/Administradores têm controle. A conta da VM tem leitura explícita no arquivo e acesso de travessia nos ancestrais. Confirmar ACL, owner e arquivo físicos antes do `ALTER ROLE esterium_backup LOGIN;`. Limpar variáveis PostgreSQL dessa sessão ao sair. O executor fará a prova efetiva de identidade, TLS e privilégios antes do dump.
4. Criar diretório de arquivos local **novo e vazio**, fora de Program Files, sem sobreposição com a configuração, segredos ou executáveis. Proteger pais contra troca/reparse. No arquivo `pgpass` e nos arquivos da configuração, conta dedicada só lê. Na raiz de arquivos, conceder à conta da VM `ReadAndExecute` + `WriteData`, sem exclusão da raiz ou criação de subdiretório. Em arquivos filhos, `Modify` herdável somente por arquivos. SYSTEM e Administradores retêm controle total, com owner administrativo, herança da raiz bloqueada e sem ACEs de outras identidades. Na CA, recusar escrita por contas não administrativas.

   Para aplicar a ACL **apenas a uma raiz nova, vazia, com pai previamente protegido e verificado**, use direitos por SID, independentes da língua do Windows:

   ```powershell
   if (Test-Path -LiteralPath $backupDir) { throw 'Use um diretório novo.' }
   New-Item -ItemType Directory -Path $backupDir -ErrorAction Stop | Out-Null
   $acl = [Security.AccessControl.DirectorySecurity]::new()
   $acl.SetAccessRuleProtection($true, $false)
   $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
   foreach ($trustedSid in 'S-1-5-18', 'S-1-5-32-544') {
       $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
           [Security.Principal.SecurityIdentifier]::new($trustedSid), 'FullControl',
           'ContainerInherit,ObjectInherit', 'None', 'Allow'))
   }
   $identity = [Security.Principal.SecurityIdentifier]::new($sid)
   $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
       $identity, 'ReadAndExecute,WriteData', 'None', 'None', 'Allow'))
   $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
       $identity, 'Modify', 'ObjectInherit', 'InheritOnly', 'Allow'))
   Set-Acl -LiteralPath $backupDir -AclObject $acl -ErrorAction Stop
   ```

5. Executar PLAN, depois Apply do provisionador assinado. Ele cria a configuração protegida sem substituir diretório existente. `CheckOnly` valida a configuração e, no primeiro comissionamento, a ACL da raiz vazia, sem abrir PostgreSQL ou SMB.

   ```powershell
   $plan = @{
       PasswordFile = $passwordFile; RootCertificate = $rootCA
       ExternalBackupDir = $external; PostgresBin = $bin
       BackupDir = $backupDir; BackupAccountSid = $sid; RetentionDays = 14
   }
   & (Join-Path $tools 'provision-esterium-backup-config.ps1') @plan
   & (Join-Path $tools 'provision-esterium-backup-config.ps1') @plan -Apply `
     -ApprovedManifestSHA256 $manifest -TrustedPublisherThumbprint $publisher
   & (Join-Path $tools 'run-esterium-scheduled-backup.ps1') -ConfigFile $config `
     -BackupAccountSid $sid -CheckOnly -CheckArchiveDirectory
   ```

## 4. Comissionar e ativar sob o token Batch

Registrar **ambas** as tarefas enquanto a raiz local ainda está vazia. As duas ficam inicialmente desabilitadas e usam o mesmo SID, comando assinado e credencial, digitada no prompt da VM. A tarefa de comissionamento é separada e não tem gatilho. O registro é somente criação. Uma tarefa preexistente exige revisão.

```powershell
$register = Join-Path $tools 'register-esterium-backup-task.ps1'
$daily = 'EsteriumERP-Backup'
$commission = 'EsteriumERP-Backup-Commissioning'
& $register -ConfigFile $config -InstallDir $install -BackupAccountSid $sid
$cred = Get-Credential -UserName "$env:COMPUTERNAME\$backupUser" -Message 'Conta Batch na VM'
$registration = @{
    ConfigFile = $config; InstallDir = $install; BackupAccountSid = $sid
    ApprovedManifestSHA256 = $manifest; TrustedPublisherThumbprint = $publisher
}
try {
    & $register @registration -Apply -RegisterDisabledDedicated -BackupCredential $cred -DailyAt '02:00'
    & $register @registration -Apply -RegisterDedicatedCommissioning -BackupCredential $cred
} finally {
    Remove-Variable cred -ErrorAction SilentlyContinue
}
Get-ScheduledTask -TaskPath '\' -TaskName $daily,$commission -ErrorAction Stop |
    Select-Object TaskName, State, Principal, Actions, Triggers, Settings
```

Conferir `Password/Limited`, estado `Disabled`, ação única no PowerShell oficial, entradas protegidas, `IgnoreNew`, trigger diário em `$daily` e zero triggers em `$commission`. Se houver erro mesmo após criação, manter ambas desabilitadas e verificar a definição. Não modificar XML ou argumentos para contornar a recusa.

Com a tarefa diária desabilitada, habilitar e iniciar somente `$commission`. Não chamar o executor diretamente em console. Para cada tentativa, anotar o horário antes do disparo e esperar término com `LastRunTime` da tentativa e tarefa fora de `Running`. Consultar histórico do Agendador junto com o resultado e estado do backup:

```powershell
Enable-ScheduledTask -TaskPath '\' -TaskName $commission -ErrorAction Stop | Out-Null
$startedUtc = [DateTime]::UtcNow
Start-ScheduledTask -TaskPath '\' -TaskName $commission -ErrorAction Stop
# Após término, confronte LastRunTime e last_run_utc com $startedUtc.
Get-ScheduledTaskInfo -TaskPath '\' -TaskName $commission -ErrorAction Stop
Get-Content -LiteralPath (Join-Path $backupDir 'backup-status.json') -Raw | ConvertFrom-Json
```

Exigir `LastTaskResult=0` e estado do backup da própria tentativa. A saída local deve incluir arquivos `.dump` e `.dump.sha256`, uma cópia no PC com os mesmos nomes e SHA-256 e `backup-status.json` atual com `state=ok`, `archive_verified=true`, `external_copy_verified=true`. Um JSON anterior ou um resultado do Agendador sem correlação com a tentativa não comprova execução. Conferir identidade, cliente, dialeto SMB 3.x e criptografia no PC.

Repetir após logoff e após reboot aprovado da VM usando a tarefa de comissionamento em contexto Batch, sem iniciar sessão interativa com o SID de backup. Confirmar a nova execução pelo Agendador e horários UTC. Conferir o par mais recente e outro anterior, produzidos por execuções distintas:

```powershell
& (Join-Path $tools 'check-esterium-backup-integrity.ps1') `
  -BackupDir $backupDir -ExternalBackupDir $external -MaxAgeHours 30 `
  -MinimumVerifiedCopies 2
```

O verificador acima exige identidade já autorizada nas duas pontas. Se nenhuma identidade de auditoria tiver ambos os acessos, cada administrador confere no próprio equipamento os mesmos dois pares de `.dump` e `.sha256`, compara nome, horário UTC, digest calculado por `Get-FileHash -Algorithm SHA256` e sidecar, e cruza as evidências. Manter a geração anterior intacta e dentro da janela de sete dias. A retenção automática é local e exige política independente no destino.

Completar os ensaios dos passos 5 e 6 para autorizar o agendamento diário. Após aceite do responsável e com o comissionamento parado, desligar e remover **somente** a tarefa de comissionamento, confirmar a definição de `$daily` e habilitá-la. Verificar a próxima execução automática após reboot aprovado, sem operador conectado. Se o resultado divergir, desabilitar `$daily` e investigar.

```powershell
Disable-ScheduledTask -TaskPath '\' -TaskName $commission -ErrorAction Stop | Out-Null
Unregister-ScheduledTask -TaskPath '\' -TaskName $commission -ErrorAction Stop
Enable-ScheduledTask -TaskPath '\' -TaskName $daily -ErrorAction Stop | Out-Null
```

## 5. Exercitar falha e recuperação

- Em ensaio isolado autorizado, indisponibilizar somente o acesso SMB desse cenário ou usar credencial inválida com identidade de teste. Não alterar criptografia ou o compartilhamento aprovado para fabricar um negativo. Confirmar código de tarefa diferente de zero, ausência de confirmação externa dessa tentativa e preservação das gerações já aprovadas. Se a falha ocorrer antes do dump, pode não existir novo arquivo local. Se ocorrer durante a cópia, preservar qualquer arquivo íntegro local e qualquer publicação incompleta para análise. Um `.dump` sem sidecar e sem comprovação própria é incompleto.
- Repetir o teste após restabelecer rede ou credencial pelo procedimento aprovado. Exigir geração nova e verificada. Conferir também recusa de credencial/conta divergente, ausência do direito Batch, ACL indevida, CA inválida, uso de papel administrativo, adulteração SHA-256 e tentativa de registro sobre tarefa existente. Fazer negativos que alterem estado só em fixtures descartáveis.
- Para suspender a rotina, usar `Disable-ScheduledTask -TaskPath '\' -TaskName 'EsteriumERP-Backup'` após confirmar o registro dedicado, e verificar que nenhuma instância continua ativa. Preservar dumps, sidecars e diagnóstico. Antes de rotacionar ou revogar, programar janela e confirmar a última geração recuperável. `ALTER ROLE esterium_backup NOLOGIN;` interrompe novos logins sem destruir papel ou dados. Ao rotacionar Windows, coordenar a senha do par. Na janela aprovada, confirmar identidade e definição da tarefa anterior, desabilitar e remover somente essa tarefa da aplicação e repetir o registro assinado das duas tarefas com `-AllowExistingArchive` para reutilizar a raiz existente após auditoria. O registro segue somente criação. Repetir comissionamento, prova pós-reboot e verificação das gerações. A rotina preserva a cópia SMB anterior.

## 6. Restaurar da cópia externa em instância isolada e medir

1. Antes do backup, preparar na base de homologação registros sintéticos identificáveis, inclusive empresa/produto, venda não fiscal, foto e miniatura. Com a origem quiescente, registrar versão/estado de `schema_migrations`, contagens e resumo do conteúdo sintético. Identificar a geração recuperável pelo timestamp UTC, nome, SHA-256 registrado na primeira conferência e tamanho. Anotar a referência de incidente simulada e o timestamp confirmado do último registro sintético no backup.
2. Copiar **o arquivo externo** e seu sidecar para disco protegido do ambiente de recuperação. Preparar outro cluster PostgreSQL 16, descartável, sem volume compartilhado com a origem, com bind loopback, porta dedicada, autenticação SCRAM/TLS e um banco vazio de nome exclusivo, como `esterium_recovery_239`. Não usar serviço ou banco ERP como destino. O operador valida a porta, a identidade do processo, a CA e a linha de conexão antes de escrever.
3. Usar `check-esterium-restore-archive.ps1` de um bundle assinado e aprovado no ambiente de recuperação, com os SHA-256 independentes do arquivo e do `pg_restore` instalado. O gate valida sidecar, arquivo, versão e inventário de tabelas e dados, inclusive `product_images`. Em sessão exclusiva do cluster de recuperação, validar com `psql` que o destino confirmado está vazio. Com variáveis `PG*` herdadas limpas, configurar apenas a identidade, password file e CA próprios do cluster descartável. Rodar `pg_restore` com porta e banco explícitos:

   ```powershell
   & (Join-Path $tools 'check-esterium-restore-archive.ps1') -ArchivePath $archive `
     -ExpectedArchiveSHA256 $approvedArchiveSHA256 -PgRestoreExe $pgRestore `
     -ExpectedPgRestoreSHA256 $approvedPgRestoreSHA256
   Get-ChildItem Env:PG* | Remove-Item
   $env:PGSSLMODE = 'verify-full'
   $env:PGSSLROOTCERT = $recoveryCA
   $env:PGPASSFILE = $recoveryPasswordFile
   & $pgRestore --exit-on-error --single-transaction --no-owner --no-privileges --no-password `
     --host=localhost --port=$recoveryPort --username=$recoveryUser `
     --dbname=esterium_recovery_239 $archive
   if ($LASTEXITCODE -ne 0) { throw 'Restauração isolada falhou.' }
   ```

4. Conferir versão e estado limpo de `schema_migrations`; empresas, usuários, produtos, vendas, itens, pagamentos, auditoria e tabelas fiscais de controle existentes. Comparar identificadores/relacionamentos sintéticos, contagens e resumos de dados da origem capturados no passo 1. Para `product_images`, comparar `tenant_id`, `product_id`, `caption`, `image_data` e `thumb_data`, incluindo hash dos bytes de foto e miniatura; ver [ensaio Windows existente](esterium-ci-cross-instance-restore.md#imagens-dos-produtos-no-backup). Confirmar que a origem continua íntegra. Este dump da aplicação omite owners e grants. O ensaio não recria automaticamente logins globais, chaves ou instalação Windows.
5. Registrar RPO observado como diferença entre a referência do incidente simulado e o último registro confirmado na geração restaurada. Registrar RTO desde início do procedimento, incluindo obtenção e validação da cópia, até verificação final do banco restaurado. Fixar limites de aceite antes do ensaio. Anotar erro, reteste e desvio quando houver. Encerrar apenas a instância de recuperação criada para o ensaio e guardar evidência sanitizada em destino protegido.

### Evidência de aceite

Conservar SHA do candidato e artefatos, pins aprovados, resultado Batch/SMB, resultados e horários do Agendador, duas gerações com hashes local/externo, cenário de rede interrompida, conferência de restauração/fotos e medições RPO/RTO. Separar `PASS`, `FAIL` e `NÃO EXECUTADO` por etapa. Não anexar dumps, senhas, caminhos sensíveis ou dados comerciais ao PR. Sem prova nesses computadores, o aceite operacional físico da #239 continua pendente.
