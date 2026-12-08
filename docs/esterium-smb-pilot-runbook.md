# G3 - piloto SMB workgroup (dois computadores)

Para configurar e homologar o backup agendado do ERP, use o [procedimento operacional da #239](esterium-backup-workgroup-runbook.md). Este piloto auxiliar observa o servidor e verifica permissões em uma pasta de sentinelas separada.

Status: procedimento candidato. Nao executado nem aprovado. Nao integra
o instalador e nao habilita o runtime dedicado.

## Pre-condicoes

- Dois equipamentos Windows fisicamente distintos, aprovados pelo tecnico;
  registrar identificadores locais, versoes, boot e IPs em evidencia restrita.
  Nao usar loopback, VM no mesmo host ou alias como prova de independencia.
- Cliente ERP com bundle assinado e manifesto/editor aprovados, conta local
  dedicada nao administrativa e direito Batch explicitamente autorizado.
- Servidor com conta local dedicada distinta por SID, sem grupos privilegiados.
  Em workgroup, validar o mecanismo de autenticacao escolhido (por exemplo,
  credencial correspondente no servidor e cliente) sem imprimir senhas.
  Nao presumir que nomes iguais implicam autenticacao.
- Pasta nova exclusiva para sentinelas, share SMB 3 com EncryptData habilitado,
  sem Guest/Anonymous/Everyone/Users como leitores, sem reparse/DFS,
  ACL NTFS e share restritas ao SID do servidor e administracao confiavel.
  Confirmar autorizacoes efetivas e ancestrais, nao so nomes dos ACEs.
- Acesso de rede aprovado apenas na LAN; nao expor SMB a internet. Nenhuma
  alteracao de firewall, ACL, conta, credencial ou direito sem consentimento.

## Ensaio e evidencias

1. Registrar nonce aleatorio de 32 hex minusculos por tentativa. O cliente,
   em tarefa manual descartavel Password/Limited (nao a tarefa de backup),
   executa o CheckRuntimeIdentity do runner assinado. O SID do cliente
   e o SID do servidor sao aprovados separadamente.
2. Cliente candidato: scripts/invoke-esterium-smb-pilot-client.ps1.
   O tecnico confere o hash do proprio script e a assinatura/manifesto do
   bundle instalado por canal independente, protege a copia do piloto e
   registra tarefa manual descartavel Password/Limited, inicialmente
   desativada. Parametros: ExpectedClient, ExpectedServer (nomes Windows
   explicitos, distintos), ShareName, ExpectedClientAccountSid,
   ApprovedRunnerSHA256 (hash do runner instalado, nao do manifesto),
   TrustedPublisherThumbprint, Nonce e ObservationSeconds (15-120, padrao
   60). ExecutePilot requer autorizacao expressa. Nao usar senha nos
   argumentos. O script valida hash e assinatura do runner fixo e exige
   CheckRuntimeIdentity antes de qualquer operacao SMB. A tarefa de backup
   continua desativada.
   CreateNew e DeleteOnClose vinculam a limpeza ao handle do sentinela
   exclusivo; gravar, flush, verificar SHA-256 pelo mesmo handle, publicar
   OBSERVE e manter aberto durante a janela. Verificar hash novamente,
   fechar e exigir FileNotFound na consulta de atributos. O cliente nao
   remove arquivos pelo nome. A releitura pelo mesmo handle nao demonstra
   reabertura independente nem persistencia em disco; o servidor ainda deve
   observar o handle e confirmar ausencia. Compatibilidade DeleteOnClose
   com Get-Item no servidor, compartilhamento, caching SMB e cleanup sob
   interrupcao permanecem sem prova real. Se algum check falhar, nao
   relaxar protecoes; recolher evidencia e revisar o piloto.
3. No servidor aprovado, o administrador executa localmente
   scripts/inspect-esterium-smb-pilot-server.ps1 com ExpectedServer,
   ExpectedClient (IP/nome exatamente como observado e previamente aprovado),
   ShareName, ExpectedShareRoot, ExpectedServerAccountSid e Nonce.
   A ferramenta exige o share criptografado, caminho local exato, conta
   local habilitada, sentinela regular, um handle e sessao correlacionados,
   cliente e conta esperados e SMB 3.x criptografado. Nao registra nomes,
   caminhos ou IDs de sessoes no stdout de sucesso.
4. Cliente fecha handle, permite exclusao automatica do proprio sentinela e confirma
   ausencia. Servidor confirma ausencia do arquivo e ausencia de alteracoes
   em ACL/share. Nao forcar encerramento de sessoes de terceiros.
5. Repetir com nonce novo apos logoff e apos reboot aprovado do cliente,
   sem usuario interativo conectado e sem net use/cmdkey/unidade mapeada.
   Correlacionar timestamps UTC, boot e execucao Batch com a observacao
   do servidor. Nao reiniciar o host com instabilidade NVMe sem autorizacao.
6. Negativos em share descartavel: conta incorreta ou sem acesso, share
   indisponivel, arquivo preexistente, identidade observada divergente e
   criptografia ausente. Nao desabilitar criptografia em share produtivo.
   Recusar qualquer erro inesperado como prova de acesso negado.
7. Guardar evidencias dos dois lados, hashes e recibo de limpeza; segredos
   nunca em argumentos, logs, codigo, chat ou arquivos de evidencia.

O observador e somente um componente da evidencia. Nao prova autenticacao
persistente, hardware distinto, ACL efetiva, hash, escrita ou cleanup por si
so. Os testes sinteticos verificam correlacao, politica de caminho, SHA-256 e guarda explicita; nao executam cmdlets SMB nem abrem UNC.
O registro fisico, ativacao e backup real continuam bloqueados.

Referencias Microsoft:
- https://learn.microsoft.com/en-us/powershell/module/smbshare/get-smbopenfile
- https://learn.microsoft.com/en-us/powershell/module/smbshare/get-smbsession
- https://learn.microsoft.com/en-us/previous-versions/windows/desktop/smb/msft-smbopenfile

## Preflight de permissoes do servidor

Antes de iniciar a tarefa manual do cliente, executar o observador com
os mesmos parametros aprovados e PreflightOnly. Exige pasta dedicada
vazia, share criptografado, conta local dedicada, ACE Change para essa
conta, Full para Administradores (SYSTEM Full opcional no share), nenhuma
ACE de outra identidade, deny ou duplicata. A raiz NTFS deve ter owner
SYSTEM/Administradores, DACL protegida, FullControl herdavel para ambos,
ReadAndExecute+WriteData na raiz para o SID dedicado e Modify herdavel
apenas por arquivos. Nao concede direitos, nao cria arquivos, nao altera
ACL. A verificacao e repetida no observador durante o handle aberto.
Registrar evidencias independentes de ACL efetiva dos ancestrais e
hardware distinto; nao presumir que ACL nominal prova acesso efetivo.
Os arquivos criados pela conta podem ter owner proprio: nao alegar
imutabilidade ou protecao contra comprometimento da conta.
Get-Item durante DeleteOnClose ainda precisa de prova fisica.

## Protecao dos ancestrais

Preflight e observacao agora percorrem ate a raiz do volume. Recusam reparse, owner nao confiavel e Allow ACE aplicavel a identidade nao confiavel com Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership, WriteAttributes, WriteExtendedAttributes ou GenericAll/GenericWrite. ACE InheritOnly nao se aplica ao ancestral em si; criacao de irmao nao equivale a substituicao do diretorio existente. A politica e conservadora, pode rejeitar volumes comuns; nao alterar ACL de volume para fazer o teste passar. Revisar caminho dedicado e acesso efetivo por token real. Nao demonstra ausencia de corridas, direitos especiais, aliases DFS ou protecao contra administrador comprometido. Observar integridade/cleanup e persistencia continua obrigatorio.
