# Backup Windows workgroup — candidato de pré-validação

Status: desenvolvimento, não aprovado para implantação. Base b82480c23951eead69f3c5a38c5726a4eaacbba9.

O modo padrão continua NetworkService (SID S-1-5-20), com o formato JSON existente. O runner aceita `-BackupAccountSid` para uma conta local dedicada apenas com `-CheckOnly`. A execução em modo dedicado é recusada antes de ler arquivos ou acessar PostgreSQL/SMB. Nenhuma alteração no agendador; o provisionador agora aceita o SID dedicado.

A pré-validação exige SID explícito de conta local habilitada, não embutida, sem associação direta a grupos locais diferentes de Users. Exige caminhos locais canônicos, verifica proprietário/ACL dos arquivos e ancestrais e rejeita reparse points. SYSTEM, Administradores e TrustedInstaller podem ser autoridades de caminhos protegidos; arquivos de configuração e senha continuam restritos a SYSTEM, Administradores e SID selecionado somente leitura. Ferramentas PostgreSQL do modo dedicado devem estar no diretório instalado PostgreSQL 16 em Program Files. O modo legado não recebe as novas verificações de caminhos neste incremento.

Limites: a verificação de grupo em pré-validação não é uma prova do token efetivo em tempo de execução. A validação positiva de conta dedicada real, ACL de todos os ancestrais, acesso sob o token de lote, integridade de ferramentas e ACLs de instalação deve ser demonstrada em Windows descartável elevado. Nenhuma identidade nova foi criada no host. Nenhuma autorização de rede concedida. O modo dedicado não deve ser utilizado no agendador até o próximo gate.

Próximos incrementos: validação positiva do provisionamento assinado em laboratório elevado; prova de identidade e restrições do token efetivo; autenticação SMB explícita por conta dedicada e logon de lote após logoff/reboot; registro inicialmente desabilitado com credencial gerenciada pelo Windows; testes positivos e negativos; validação do pacote assinado. Não persistir credenciais em JSON, argumentos, código ou logs. Não relaxar SMB/TLS, ACLs ou assinatura. A habilitação requer aceite independente.

## Incremento 2 - provisionamento por SID

O provisionador mantém o formato JSON e a identidade NetworkService por padrão. O parâmetro BackupAccountSid seleciona a ACL de leitura e execução do diretório de staging e a ACL de leitura do arquivo. Para o modo dedicado, o proprietário de ambos é Administradores. Apply exige elevação, assinatura e aprovação independente; o runner valida a configuração antes da publicação. O PGPASSFILE existente permanece intacto. O modo dedicado ainda recusa execução real. PLAN não cria arquivos. Dez testes locais de PLAN, identidade e recusa de aprovação inválida passaram antes da reinicialização; após a recuperação, AST e diff check passaram. Apply positivo e autenticação SMB continuam pendentes.

## Incremento 3 - diagnóstico de identidade em execução

O runner aceita CheckRuntimeIdentity somente junto de CheckOnly e SID dedicado. A sondagem isolada usa o token atual, exige SID esperado, rejeita administradores e logon interativo, exige grupo Batch e rejeita grupos não previstos. Ela retorna antes de acessar configuração, banco, SMB ou agendador. A execução real dedicada continua bloqueada. Sete testes locais de fronteira passaram, incluindo o token interativo real. Cinco cenários de rejeição foram adicionados ao CI existente. A prova positiva com token de lote, a inspeção completa de atributos de grupos (inclusive deny-only), privilégios do token e a verificação da conta local continuam pendentes; a sondagem não deve ser usada como autorização de execução. Nenhum serviço, tarefa ou conta foi criado.
