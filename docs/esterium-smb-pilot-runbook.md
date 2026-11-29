# G3 - piloto SMB workgroup (dois computadores)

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
2. Em codigo de piloto revisado e aprovado, sem mapear unidade, usar somente
   a UNC exata do share descartavel. Criar exclusivamente
   esterium-smb-pilot-<nonce>.sentinel com CreateNew e no maximo 4096 bytes
   inertes; flush, fechar, reler, verificar SHA-256. Reabrir para leitura
   e manter o handle por janela limitada para observacao do servidor.
   O cliente ainda precisa de ferramenta de piloto; nao executar este
   procedimento improvisando um script elevado ou usando backup real.
3. No servidor aprovado, o administrador executa localmente
   scripts/inspect-esterium-smb-pilot-server.ps1 com ExpectedServer,
   ExpectedClient (IP/nome exatamente como observado e previamente aprovado),
   ShareName, ExpectedShareRoot, ExpectedServerAccountSid e Nonce.
   A ferramenta exige o share criptografado, caminho local exato, conta
   local habilitada, sentinela regular, um handle e sessao correlacionados,
   cliente e conta esperados e SMB 3.x criptografado. Nao registra nomes,
   caminhos ou IDs de sessoes no stdout de sucesso.
4. Cliente fecha handle, exclui somente o sentinela criado por ele e confirma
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
so. O teste sintetico verifica a correlacao, nao executa cmdlets SMB.
O registro fisico, ativacao e backup real continuam bloqueados.

Referencias Microsoft:
- https://learn.microsoft.com/en-us/powershell/module/smbshare/get-smbopenfile
- https://learn.microsoft.com/en-us/powershell/module/smbshare/get-smbsession
- https://learn.microsoft.com/en-us/previous-versions/windows/desktop/smb/msft-smbopenfile
