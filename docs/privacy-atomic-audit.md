# Auditoria transacional de ações críticas de privacidade

## Estado do candidato #292 (6639ebcc)

Criação de solicitação, alteração de status, registro e revogação de consentimento, anonimização de cliente/usuário e bloqueio de usuário escrevem o evento de sucesso na mesma transação PostgreSQL da mutação. Falha no INSERT de auditoria reverte a mutação. O contexto autenticado determina tenant e operador; a solicitação determina o recurso. Consentimento novo exige titular identificado. Bloqueio de cliente não é admitido.

A alteração de status usa compare-and-set. As ações sobre o titular bloqueiam a solicitação correspondente, exigem estado in_progress, tipo compatível e operador ativo; anonimização e bloqueio concluem a solicitação na mesma transação. Exportação exige solicitação export em andamento, snapshot consistente e auditoria confirmada antes da entrega; não conclui automaticamente a solicitação. Limite atual de 200 registros por coleção: excedente é recusado sem exportação parcial; exportação ampliada é [projeto não implementado](privacy/full-export-design.md). Conflito de serialização retorna conflito, sem replay automático.

O operador ativo é verificado com bloqueio transacional para as quatro mutações de solicitação/consentimento. A verificação não transforma a auditoria histórica em autorização de novas ações e não estabelece um bloqueio universal para alterações externas de permissões.

## Evidência e limites

- [CI #292](https://github.com/GustavoMFDS/SistemaERP/actions/runs/47993001766): 21/21 jobs; integração 147229487916 executou os oito cenários de concorrência (revogação primeiro e operação primeiro) duas vezes, 16/16. Fixtures sintéticas, sem dados reais. Testes incluem falhas de auditoria, rollback, estado obsoleto, vínculo inativo, contagens e controles positivos.
- [Windows Setup #292](https://github.com/GustavoMFDS/SistemaERP/actions/runs/47993001735): 6/6 aplicáveis, quatro skips condicionais.

Estes resultados pertencem ao SHA 6639ebccffd8e573887e44bac486f6c18e90a64c, candidato separado da Foundation congelada. Não representam aceite legal, físico ou comercial. Exportação ampliada, política de retenção e alterações externas de permissões continuam fora desta comprovação. Ver [reconciliação histórica](handoff/rc1-historical-round8-reconciliation.md).
