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
| Commit funcional | `dee3983e660f51b93f85bf76b1386bc678c10bac` |
| Migrações SQL | Sem alterações; fixture exige schema 56 ou superior e mantém as migrations idênticas |
| Gate hospedado do head atual | Acompanhar os checks e artefatos vinculados ao head vivo do [PR #276](https://github.com/GustavoMFDS/SistemaERP/pull/276) |
| VM/VirtualBox nesta tarefa | Não acessada |
| `main` | Intocada |

O commit funcional parte da árvore do recurso já integrado ao Foundation. O PR #275
está fechado/mergeado; seus hashes e artefatos são evidência histórica, não mídia
para esta homologação. O candidato novo ainda exige CI do próprio PR e aprovação
independente do artefato antes de qualquer uso físico.

## Resultado local

| Gate | Resultado | Limite |
|---|---|---|
| `go test ./...` | PASS | Pacotes Go; sem instalação Windows real |
| `go vet ./...` | PASS | Análise estática Go |
| `npm run build` | PASS | Build de produção web |
| ESLint + TypeScript da spec instalada | PASS | Não executou E2E contra serviço instalado |
| Playwright `--list` | PASS, 12 casos | Descoberta apenas; execução depende do runner Windows efêmero |
| Parser PowerShell + `git diff --check` | PASS | Sintaxe/whitespace; não equivale a assinatura ou Apply |
| Fixture de cópia externa sintética | PASS | Bytes temporários; não autenticou SMB nem restaurou banco |
| Gate de validade TLS sintética | PASS | Não alterou serviço, trust store ou relógio |

## Mudanças e salvaguardas

- Provisionador local assinado cria duas empresas e dois usuários estritamente
  sintéticos, com funções diferentes por tenant, dados mínimos de catálogo e
  estoque, sem vendas, XML ou chamada SEFAZ.
- Provisionamento só aceita a identidade placeholder exata `Empresa Padrão`
  com CNPJ `00000000000000`, banco local com TLS `verify-full`, schema atual,
  único administrador inicial e suas memberships padrão, papel PostgreSQL sem
  privilégios elevados e todas as tabelas de dados operacionais inventariadas
  nas migrations vazias. Cada transição revalida essa identidade e recusa estado operacional
  adicional. Senhas seguem por stdin; Apply exige opt-in e confirmação literal.
- Fixture hospedada verifica idempotência concorrente, recusa fora de
  `APP_ENV=homologation`, suspensão/reativação/revogação e isolamento/RBAC por
  Playwright. Ela roda apenas no Windows hospedado descartável.
- Diagnóstico assinado verifica manifesto/editor, serviço já ativo e
  PostgreSQL TLS/schema junto às primitivas de TLS/autenticação/sessão Garnet.
  Não inicia nem para serviço; escreve somente chaves Garnet sintéticas e
  temporárias. Falhas não exibem detalhes de conexão.
- CI Windows também executa os gates integrados de backup e update/rollback
  sintéticos. Eles não provam SMB real, restauração física ou preservação de
  fila/caixa durante atualização real.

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
