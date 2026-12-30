# Changelog

Todas as mudanças relevantes deste projeto são documentadas neste arquivo.

O formato segue [Keep a Changelog](https://keepachangelog.com/pt-BR/1.1.0/)
e o versionamento segue [SemVer](https://semver.org/lang/pt-BR/).

> Histórico anterior à v2.0.0 (série v1.x — OpenVPN, migração para swanctl/vici,
> IPsec HA/failover) está em [`docs/PROGRESS.md`](docs/PROGRESS.md).

## [Não lançado]

## [2.3.7] — 2026-12-30
### Segurança
- **Sessões encerradas na troca de senha e no logout**: o refresh token continuava válido por
  7 dias depois de um logout, de uma troca de senha ou de um reset feito pelo admin. Agora o
  logout encerra aquela sessão de login inteira (inclusive cópias antigas do cookie) e
  funciona mesmo com o access token já expirado; trocar/redefinir a senha, ou regenerar a
  API key de uma service account, encerra todas as sessões daquele usuário (o navegador
  que fez a troca continua logado). Service accounts não obtêm sessão de navegador.
- **Bloqueio de login por origem**: 8 senhas erradas para `admin`, vindas de qualquer lugar,
  bloqueavam o login do admin de verdade por 15 minutos. O limite de 8 passa a valer por
  usuário + IP de origem; continua existindo um teto por usuário somando todas as origens (40).
- **Dependências do backend atualizadas**: FastAPI 0.109 → 0.170, Starlette 0.35 → 1.11
  (inclui a correção do upload multipart sem login que esgotava memória), pydantic, uvicorn,
  cryptography, paramiko e python-multipart. `python-jose` (com falhas sem correção) foi
  trocado por PyJWT; os tokens já emitidos continuam válidos.
- **Imagem do backend sem o que não usa**: celery, flower, aiohttp, jinja2 e as ferramentas
  de teste/lint saíram da imagem (ficam em `requirements-dev.txt`).
- **Senhas fora do log**: um erro de validação gravava no log, e devolvia na resposta, o
  valor enviado — inclusive senhas. O log passa a ter só o campo e o motivo.
- **Auditoria de ações sensíveis** que não deixavam registro: download e restore de backup,
  export de túnel IPsec (com PSK), visualização dos segredos IPsec, liberação/alteração/
  revogação de acesso VPN, derrubada de sessão, Trusted Hosts e regeneração de API key.
- `/health` não informa mais a versão nem o ambiente para quem não está autenticado.
- A trava que impede subir em produção com segredo padrão cobre também os valores de exemplo
  do `.env.example`.

### Adicionado
- **Backup completo inclui o PKI do OpenVPN** (chave da CA, índice e certificados emitidos).
  Antes, um restore em máquina nova perdia a CA original: não dava para emitir nem revogar
  certificados dos usuários existentes. O restore substitui o PKI da instalação pelo do
  backup. **O arquivo de backup passa a conter a chave privada da CA — guarde-o como tal.**
  Backups antigos (sem o PKI) continuam restaurando como antes.
- **Aviso de MFA pendente**: conta marcada como "MFA obrigatório" que ainda não configurou o
  MFA vê um aviso no painel a cada login, com atalho para configurar e opção "Agora não".

### Atenção ao atualizar
- **Backup agendado por SFTP para servidores antigos**: o paramiko 5 não oferece mais
  `ssh-rsa` (SHA-1) nem `diffie-hellman-group14-sha1`. Depois de atualizar, use "executar
  agora" em cada backup agendado para confirmar que o destino ainda aceita a conexão.

### Corrigido
- **Preview do firewall (`/firewall/config`) retornava erro 500** quando alguma regra tinha
  rede de origem ou destino.

## [2.3.6] — 2026-12-30
### Corrigido
- **Instalação nova da v2.3.5 não subia o OpenVPN**: com o volume vazio, o `start.sh` abortava
  ao ler o grupo do `server.conf`, que ainda não existe na primeira subida, e o container
  ficava reiniciando. Só afeta instalações novas feitas na 2.3.5; quem atualizou não é
  afetado. Quem instalou a 2.3.5 do zero resolve atualizando.

### Segurança
- **Status do update sem o log para quem não está autenticado**: `/update-agent/status` é
  lido pelo painel sem login (o backend está fora durante o update) e devolvia também o log
  do update — saída de build, caminhos, versões. Passa a devolver só o progresso; o log
  vem pelo backend, autenticado, e o painel o busca quando um update falha.
- **Imagem base do OpenVPN: Alpine 3.19 (sem suporte) → 3.23**, mantendo o OpenVPN na série
  2.6 (2.6.16 → 2.6.23). A 3.24+ já traz o OpenVPN 2.7, que remove opções que um
  `server.conf` antigo pode ter; esse salto fica para ser feito de propósito.
- **Imagens base atualizadas a cada update** (`--pull`), em vez de ficarem para sempre na
  cópia baixada na instalação. Sem acesso ao registry, o update segue com as que já tem.
- **Restore valida o arquivo enviado**: só aceita arquivos e diretórios comuns com caminhos
  relativos (sem links, dispositivos ou caminhos absolutos), no arquivo e no pacote de PKI.

### Alterado
- A verificação de saúde ao final do restore também passa a olhar o backend de verdade.

## [2.3.5] — 2026-12-30
### Segurança
- **MFA ativado pelo próprio usuário passa a valer no login do painel**: o código só era
  pedido quando o admin também marcava "MFA obrigatório"; quem ativava por conta própria
  continuava entrando só com a senha. Agora é pedido sempre que o MFA está ativo. Quem
  perdeu o autenticador usa um código de backup ou pede ao admin o reset de MFA. O acesso
  VPN não muda (continua recusado só para contas com MFA obrigatório).
- **Tokens dos agentes fora das units do systemd**: os tokens do ipsec-agent e do
  update-agent ficavam em arquivos de unit legíveis por qualquer usuário do host (e no
  `systemctl show`). Passam para arquivos `*.env` só de root; instalações existentes são
  migradas sozinhas no update.
- **Chave da CA e ccd do OpenVPN**: o PKI (incluindo `ca.key`) e o diretório `ccd` ficavam
  com permissão 777 no volume. O processo do OpenVPN, que roda sem privilégio e é o que
  fica exposto à internet, conseguia ler a chave da CA e reescrever o IP/rotas de qualquer
  cliente. O PKI passa a ser só do backend e o `ccd` fica somente leitura para o OpenVPN.

## [2.3.4] — 2026-12-30
### Corrigido
Achados ao testar a v2.3.3 com disco cheio de verdade e com um rollback real.
- **Update com disco cheio durante o build**: quando o build esgotava o disco (0 MB), o
  `update.sh` não conseguia restaurar a versão anterior nem gravar o resultado — o box ficava
  com os arquivos da versão nova, os containers da antiga e o status em branco. Agora o
  espaço do build que falhou é liberado antes de restaurar e de reportar, e a mensagem diz
  que foi falta de disco.
- **Status do update**: uma gravação que falha não apaga mais o status anterior, e o
  update-agent reconhece um update que morreu sem reportar (processo interrompido, reboot,
  disco cheio) em vez de mostrar "em andamento" para sempre e recusar novos updates.
- **Rollback automático** restaura também o arquivo `VERSION` — antes o painel continuava
  mostrando a versão que tinha acabado de ser desfeita.

## [2.3.3] — 2026-12-30
### Alterado
- **Update pelo painel não falha mais por falta de disco**: antes de mexer em qualquer coisa
  o `update.sh` mede o espaço livre (diretório de instalação e os dois armazenamentos do
  Docker) e, se houver menos de 3 GB, libera sozinho o que é seguro — imagens antigas sem
  uso e cache de build de updates anteriores e, se ainda faltar, backups pré-update antigos
  (mantém os 3 mais recentes). Se mesmo assim não couber, o update para ali com uma
  mensagem dizendo quanto falta, sem ter alterado nada.
- **Build que falha é repetido uma vez** depois de uma limpeza completa do cache; se falhar
  de novo, os arquivos e a versão anteriores são restaurados — acabou o estado "painel diz
  versão nova, tela é a antiga".
- **Limpeza ao final de todo update**: as imagens substituídas e o cache de build antigo são
  removidos, então o uso de disco para de crescer a cada atualização.
- **Verificação de saúde do update passa a olhar o backend de verdade**: o teste antigo
  (`curl http://localhost/health`) era respondido pelo frontend enquanto o backend estava
  fora ou subindo, então um backend quebrado passava e o rollback automático não disparava.
  Agora exige o healthcheck do próprio container do backend, além da resposta do Traefik.
- O `update.sh` que roda num update é o da versão que está saindo; para o primeiro update
  já ser protegido, o ipsec-agent (atualizado antes do build) faz a mesma limpeza quando o
  disco está abaixo de 4 GB.

## [2.3.2] — 2026-12-30
### Segurança
Atualização recomendada para todas as instalações. Nenhuma ação manual: tudo entra pelo
update do painel.
- **Endpoints dos hooks do OpenVPN exigem segredo**: `/api/v1/vpn/auth` e
  `/api/v1/vpn/connections/connect|disconnect` aceitavam chamadas sem autenticação pela
  internet — dava para testar senhas sem limite de tentativas e forjar registros de conexão.
  O container OpenVPN gera um segredo no volume compartilhado e o backend recusa (401)
  qualquer chamada sem ele. A autenticação da VPN ganha limite de tentativas próprio
  (10 por usuário / 60 por IP em 15 min), separado do login do painel.
- **Hook de autenticação da VPN**: o corpo da requisição era montado por concatenação, e uma
  senha com aspas permitia autenticar como um usuário e abrir a sessão com o nome de outro.
  Os três hooks montam o JSON com `jq`.
- **Acesso VPN é só por concessão do admin**: um usuário comum conseguia criar o próprio
  perfil VPN (`POST /vpn/profile`) e reativar um perfil desativado regenerando o certificado.
  A criação passa a ser só de admin e a regeneração é recusada em perfil desativado/revogado.
- **MFA**: uma requisição só com a senha zerava o contador de falhas, permitindo tentativas
  ilimitadas do código. O contador só zera no login completo.
- **Porta de management do OpenVPN** (7505) bloqueada pelo lado do túnel — um cliente VPN
  conseguia alcançá-la.
- **Validação de IPs/redes/hosts**: os validadores aceitavam qualquer texto depois de `%`
  (scope id IPv6), inclusive quebra de linha, `}` e aspas, em campos que vão para o
  `swanctl.conf`, `server.conf` e `.ovpn`. Validação estrita em IPsec, VPN e firewall;
  `server_host` e domínios de split-DNS passam a ser validados, e os valores da VPN são
  reconferidos na hora de gerar os arquivos.
- **HTTP → HTTPS**: a porta 80 servia o painel e a API em texto claro. O painel redireciona
  para HTTPS e a API recusa chamadas em HTTP. Quem termina o TLS antes do Traefik desliga
  com `FORCE_HTTPS=false` no `.env` (API) **e** `FORCE_HTTPS=false` em `environment:` do
  serviço `frontend` no `docker-compose.yml` (instalações novas já leem do `.env`).
- **Cotas**: o usuário conseguia alterar os próprios limites (conexões simultâneas, banda,
  cota mensal) em `PATCH /users/me`.

## [2.3.1] — 2026-12-30
### Corrigido
- **Dashboard — seletor de túnel do card IPsec ilegível**: a lista de opções abria com o
  fundo branco padrão do navegador e o texto claro do tema por cima. O seletor passa a usar
  o mesmo fundo opaco dos demais selects, e toda lista de `<select>` nativo herda as cores
  do tema.

### Alterado
- **Export FortiGate — conferência pós-colagem**: o script gerado ganhou o passo "0) CONFIRA"
  com os comandos já preenchidos (interfaces, as duas policies e a rota), e o formulário
  avisa que o nome das interfaces precisa ser exato. O FortiOS diferencia maiúsculas de
  minúsculas (`VLAN 10` ≠ `vlan 10`): com o nome errado o CLI recusa as duas policies e o
  resto aplica — túnel sobe, FortiGate→EdgeGate funciona e EdgeGate→LAN é descartado.

### Validado
- **ARM64**: instalação limpa em EC2 `t4g.small` (Ubuntu 26.04, strongSwan 6.0.4) sem
  alterações no projeto — túnel route-based com failover contra FortiGate, tráfego nos dois
  sentidos e sobrevivência a reboot.

## [2.3.0] — 2026-10-20
### Adicionado
- **Gestão de acesso VPN por usuário no painel** (aba Usuários), coluna "Acesso VPN":
  - **Reatribuir o IP fixo** de um usuário direto pela UI (antes só era possível mexendo no
    banco). A operação sincroniza banco + `ip_pool` + o CCD do OpenVPN (`ifconfig-push`) e
    derruba a sessão ativa, com validações de subrede/gateway/broadcast/IP reservado e
    guardrail de sobreposição pela constraint `UNIQUE` (corrida de concorrência tratada).
  - **Acesso VPN opt-in**: criar usuário **não** provisiona mais o perfil VPN
    automaticamente; o admin libera explicitamente ("Liberar VPN", gera certificado + IP).
  - **Desativar/Reativar** acesso de forma reversível, **preservando o IP e o `.ovpn`** (o
    certificado não é tocado); desativar derruba a sessão ativa na hora.
  - Ações disponíveis também para usuários do **Active Directory** (o acesso VPN é
    gerenciado pelo EdgeGate, não pelo AD).

### Alterado
- **O acesso ao OpenVPN agora é enforced no `/vpn/auth`**: só conecta quem tem um perfil
  VPN **ativo**. Antes, qualquer conta ativa com senha válida conectava (recebendo um IP
  dinâmico do pool) mesmo sem perfil. Perfis ativos existentes **não são afetados**; contas
  que conectavam sem perfil passam a precisar de acesso liberado pelo painel.

## [2.2.2] — 2026-10-01
## [2.2.1] — 2026-10-01
## [2.2.0] — 2026-09-29

> **Release consolidado do IPsec route-based/failover.** As versões 2.1.0 e 2.1.1 foram
> publicadas e **retiradas antes de qualquer distribuição** (ninguém as recebeu); todo o
> conteúdo delas está descrito aqui, já com as correções aplicadas. Validado em homolog
> contra o FortiGate de produção (failover automático + switch manual + re-import via UI).

### Adicionado
- **IPsec route-based (interface XFRM) com failover determinístico** — novo modo de
  encaminhamento (`policy` | `route`, **`route` é o default** para novas conexões; as
  existentes seguem `policy`). Cada endpoint do peer vira uma conn própria (`<nome>-p` /
  `<nome>-b`) amarrada a um `if_id` e a uma interface `eg-<if_id>`; o primário/backup é
  escolhido por **métrica de rota**, com um hook `updown` que gerencia a rota na
  subida/queda da SA. Resolve a oscilação em que os dois túneis do peer compartilhavam um
  único reqid/policy e o caminho ativo trocava a cada rekey.
  - Model: colunas `forwarding_mode` + `if_id_base`; `to_swanctl_routebased()`,
    `xfrm_ifaces()`; migrations `017`/`018` (idempotentes, `server_default` preserva as
    conexões existentes).
  - Service: `generate_swanctl_config` escolhe route/policy por conexão; `apply_config`
    reconcilia as interfaces XFRM via agent antes do reload; start/stop/status cientes
    das sub-conns `-p`/`-b`.
  - ipsec-agent: `POST /routebased/apply` (cria/limpa interfaces XFRM + updown + mapa de
    métricas, reconciliando as rotas vivas) e `POST /routebased/active` (caminho ativo).
- **Gating por vendor (tipo de firewall)** — campo **"Tipo de firewall"** (FortiGate |
  Outro) que **deriva** o modo de encaminhamento e as capacidades: FortiGate →
  route-based + dual-link (2º WAN) + export FortiGate; Outro → policy-based, single-link.
- **Switch manual primário/backup** (route-based) — troca o caminho ativo por **swap de
  métrica** (via `/routebased/apply`), sem bloquear peer e **sem reload**: as duas SAs
  seguem ESTABLISHED, sem derrubar nem re-negociar o túnel. UI com toast imediato e
  indicador **"Alternando…"** (spinner) na linha enquanto efetiva.
- **Formulário de IPsec em painéis colapsáveis** (Network · Authentication · Fase 1 ·
  Fase 2 · Avançado), estilo FortiGate, com o Gateway Local **auto-detectado** e o link
  de backup (2º WAN) num toggle — visível só para FortiGate.

### Export FortiGate
- **Failover ativo/ativo para o mesmo IP de peer.** Com os dois túneis apontando para o
  mesmo `remote-gw` (nosso EdgeGate) e `net-device disable`, o FortiGate só originava pelo
  1º túnel — o 2º (backup) recebia mas nunca encriptava a saída (`enc=0`) e o failover não
  passava dado pelo backup. O export (modo failover) agora emite **`set net-device
  enable`** nos dois phase1 + um bloco **`config system interface`** com **IPs de túnel
  `/32` distintos por path** (link-local `169.254.x`), dando identidade própria a cada
  túnel. Single-link segue `net-device disable` (sem conflito de mesmo-peer). Validado em
  homolog (failover automático ~3-4s + switch manual, passando dado pelo backup).
- **Base de IDs do SD-WAN parametrizável (`sdwan_base`)** — não sobrescreve mais um SD-WAN
  existente (members `base`/`base+1`, service `base`); emite limiares de SLA realistas
  (loss/latency/jitter) e `link-cost-factor packet-loss`.

### Corrigido
- **DPD:** emite o valor canônico do swanctl (`start`, não `restart`) e usa
  `dpd_delay = 3s` no route-based → failover automático em ~3-4s (era ~8s). Não afeta
  policy-based.
- **Bytes 0 B** no detalhe da conexão e no dashboard de banda — o parser não casava a
  linha de SA route-based (anotação de `if_id`).
- Botão de refresh do status sem feedback visual (agora com spinner/disabled).

## [2.1.1] — 2026-09-29 [RETIRADA]

Publicada e **retirada** antes de qualquer distribuição (ninguém a recebeu). Conteúdo
consolidado na seção **[Não lançado] → 2.2.0** acima.

## [2.1.0] — 2026-09-29 [RETIRADA]

Publicada e **retirada** antes de qualquer distribuição (ninguém a recebeu). Conteúdo
consolidado na seção **[Não lançado] → 2.2.0** acima.

## [2.0.12] — 2026-09-14
### Corrigido
- **IPsec: auto-recuperação de túnel após queda de WAN** (`retry_initiate_interval`).
  Sem esse ajuste, quando uma queda de peer/WAN esgotava os retransmits afinados, o
  charon desistia ("establishing IKE_SA failed, peer not responding") e o túnel ficava
  caído até um initiate manual (observado num site single-link SC/Claro, ~50 min down).
  `install.sh` injeta os settings de retransmit/retry de forma idempotente (por setting)
  e adiciona `retry_initiate_interval=60`; `update.sh` faz self-heal em boxes existentes
  a cada update via `swanctl --reload-settings`.

## [2.0.11] — 2026-09-11
### Adicionado
- **Dashboard: throughput por protocolo com breakdown de IPsec por túnel.** Gráficos
  independentes de OpenVPN e IPsec com seletor de janela; amostragem de banda por
  túnel (migration `016` adiciona `tunnel_name` nullable a `bandwidth_samples`); o
  agregado filtra `tunnel_name IS NULL` para não duplicar. Linhas de referência de
  pico/média e readout de hover em slot fixo (sem "pular" o layout). Validado em
  gateway de dois túneis (soma por túnel = agregado, sem double-count).

## [2.0.10] — 2026-09-08
### Corrigido
- **nat-agent: cria automaticamente as regras FORWARD site-a-site dos túneis IPsec**
  (#4). Em hosts com política FORWARD restritiva (UFW `deny (routed)`), o tráfego entre
  a subnet local e a remota do túnel era descartado silenciosamente. `apply_ipsec_forwarding()`
  insere regras ACCEPT idempotentes (tag `vpn-ipsec-fwd`) no topo do FORWARD para
  `left_subnet <-> right_subnet` (ambos os sentidos), no startup, no `POST /apply` e no
  `POST /gateway/apply`.

## [2.0.9] — 2026-08-26
### Corrigido
- **Backup: migration `014` idempotente** para evitar crash-loop no boot. Guarda o
  `CREATE TABLE/INDEX` atrás de um check do inspector, para que `alembic upgrade head`
  tolere um DB onde `backup_schedules` já existe mas `alembic_version` ainda está < 014
  (box que rodou deploy manual/feature-branch antes da release). Sem o guard, dava
  `DuplicateTableError` e o backend reiniciava em loop.

## [2.0.8] — 2026-08-26
### Adicionado
- **Módulo de Backup Agendado (SFTP)**, no estilo FortiGate: um agendamento nomeado gera
  um backup completo (dump do Postgres + PKI do OpenVPN + manifest, `.tar.gz`) e envia por
  SFTP em horários HH:MM diários. Model `BackupSchedule` + migration `014`; `is_due()`
  tz-aware; upload via paramiko; placeholders `{hostname}/{name}/{date}/{time}/{datetime}`;
  CRUD `/backups` (admin) + `POST /{id}/run`; scheduler em background (advisory lock, tick
  30s) em `SCHEDULER_TIMEZONE`; auditoria do run manual e agendado; página "Backup" no painel.

## [2.0.7] — 2026-08-26
### Corrigido
- **Export FortiGate: PFS do phase2 espelha o ESP.** O gerador derivava o `dhgrp` do
  phase2 a partir do cipher do **IKE** (grupo 14), ignorando o ESP, e habilitava PFS grupo
  14 no phase2 do FortiGate mesmo quando o `esp_cipher` não tinha grupo DH — enquanto o
  swanctl rodava o CHILD_SA **sem PFS**. Resultado: o túnel subia mas o rekey do CHILD_SA
  morria com `NO_PROPOSAL_CHOSEN` a cada key-lifetime. Agora o PFS do phase2 espelha o
  `esp_cipher` (`set pfs enable`/`set dhgrp <grp>` quando há grupo DH, senão `disable`).

## [2.0.6] — 2026-08-26
### Corrigido
- **IPsec failover: fim do flap (`unique = no`).** Conexões com failover (backup peer /
  dois WANs) davam flap a cada ciclo de DPD (~10s): com o default `uniqueids=yes`, o
  INITIAL_CONTACT de cada túnel novo apagava o outro no responder. `to_swanctl()` passa a
  emitir `unique = no` apenas para conexões com `right_ip_backup`, deixando os dois paths
  coexistirem como SAs separadas. Validado ao vivo (2 IKE + 2 CHILD SAs estáveis 3+ min,
  zero INITIAL_CONTACT/delete).

## [2.0.5] — 2026-08-26
### Segurança
- **Remediação de segurança consolidada** (review + fixes, a maioria validada ao vivo em
  homolog). Detalhes em `docs/security-review-2026-08.md` e `docs/remediation-table-2026-08.md`.
  - 🔴 **H1** command injection → RCE root no container OpenVPN (validação de `username` +
    kill via stdin, sem `bash -c`).
  - 🔴 **H6** `docker.sock` 666 = root do host para qualquer usuário local (660 + grupo docker).
  - 🔴 **C1** secrets default assinando JWT (admin forjável) — validador fail-closed recusa
    subir em produção com secrets default.
  - 🟠 **H2** login sem rate-limit (brute force) → janelas por IP/usuário no Redis → 429.
  - 🟠 **H3** tokens no localStorage (roubo por XSS) → refresh token em cookie HttpOnly/Secure/SameSite.
  - 🟠 **M8** logout não revogava o JWT → `jti` + blacklist no Redis.
  - 🟠 **H4** injeção de config via nome/desc de regra de firewall + `push_dns_domains`.
  - 🟡 **M1** injeção de config no IPsec (name/psk) — validadores + escaping de PSK.
  - 🟡 **M4** chave PEM privada hardcoded no fonte → cert self-signed efêmero em runtime.
  - 🟡 **M5** comparação de token não constant-time → `hmac.compare_digest`.
  - 🟡 **M6** dashboard/API do Traefik inseguros (`api.insecure=false`).
  - 🟡 **M7** nginx do frontend sem HSTS/CSP → HSTS + CSP + Referrer-Policy.
  - 🟡 **M9** CORS wildcard de methods/headers → lista explícita.
  - 🟡 **M3** Grafana admin/admin default → senha obrigatória.
  - 🟡 **M10** `python-multipart` CVE-2024-24762 + deps duplicadas → dedupe + bump 0.0.18.
  - 🟢 **L3** `TrustedHost` `["*"]` → `ALLOWED_HOSTS` configurável.
### Adicionado
- Mensagens de erro amigáveis no frontend (`getApiErrorMessage`), agente de review
  `security-guardian` versionado e pre-commit local (gitleaks + bandit).
### Corrigido
- `install.sh` faz `chown` do bind mount `/app/data` para o uid do backend (corrige 500 ao
  salvar config do servidor); task de startup reaplica firewall VPN + NAT gateway do DB
  após recreate/update.

## [2.0.4] — 2026-08-25
### Corrigido
- **update-agent: self-heal da rota de progresso do update** + fallback no frontend. O
  frontend faz poll de `/update-agent/status` por uma rota dinâmica do traefik (não
  bind-mounted); se o volume a perde, o poll quebra silenciosamente (recebe o HTML do SPA
  em vez de JSON) e trava em "Reiniciando serviços…" para sempre. `update.sh` re-injeta a
  rota de forma idempotente a cada update; o card escala a mensagem após ~30s sem resposta.

## [2.0.3] — 2026-08-25
### Adicionado
- **MFA self-service:** o usuário remove o próprio MFA só com a senha da conta (TOTP
  opcional — recuperação de authenticator perdido), bloqueado quando `mfa_required`.
- **Admin reset de MFA:** `POST /users/{id}/mfa/reset` limpa o segredo TOTP + backup codes.
- **Entrada manual do segredo** no setup de MFA (alternativa ao QR).
- Aba "Monitoramento" na referência da API (filtra os 22 endpoints read-only) + gerador
  versionado (`scripts/gen-api-docs.py`).
### Corrigido
- Referência da API carregada via Blob URL / script externo para rodar sob CSP (o `srcDoc`
  grande era truncado, derrubando a busca e a aba Monitoramento).

## [2.0.2] — 2026-08-25
### Segurança
- **Docs interativos da API desabilitados por padrão em produção.** Swagger `/docs`, ReDoc
  `/redoc` e `/openapi.json` expunham toda a superfície da API e a versão exata **sem
  autenticação**. Agora atrás de `ENABLE_API_DOCS` (default false; DEBUG força on); quando
  desabilitados, retornam 404.
### Adicionado
- **Referência da API in-app autenticada** (substitui o Swagger público): página curada e
  self-contained servida só para admin autenticado, renderizada em iframe sandboxed com o
  tema do painel.

## [2.0.1] — 2026-08-24
### Adicionado
- **Backup completo pelo painel:** `GET /system/backup` (admin) faz dump do DB
  (`pg_dump --no-owner --no-acl`) + tar da PKI do OpenVPN, empacota `.tar.gz` restore-ready
  e faz stream do download; botão "Baixar backup".
- **Restore pelo painel** (upload + type-to-confirm): `restore.sh` no host + `POST /restore`
  (detached, destrutivo, recria a stack — espelha o `update.sh`).
### Corrigido
- **Let's Encrypt para o domínio do painel:** `install.sh` passa a emitir routers `Host(...)`
  seguros com `certresolver=letsencrypt` (antes só gerava routers de IP/self-signed, então o
  ACME nunca disparava); reemissão força `--force-recreate` do traefik.
### Alterado
- Scripts de release espelham a versão em `frontend/package.json` e `backend/app/__init__.py`
  (fonte única = `VERSION`); templates de issue/PR em `.github/`.

## [2.0.0] — 2026-08-22
- **Release público inicial do EdgeGate v2.0.0.**

[Não lançado]: https://github.com/7Calvin/edgegate/compare/v2.3.7...HEAD
[2.3.7]: https://github.com/7Calvin/edgegate/compare/v2.3.6...v2.3.7
[2.3.6]: https://github.com/7Calvin/edgegate/compare/v2.3.5...v2.3.6
[2.3.5]: https://github.com/7Calvin/edgegate/compare/v2.3.4...v2.3.5
[2.3.4]: https://github.com/7Calvin/edgegate/compare/v2.3.3...v2.3.4
[2.3.3]: https://github.com/7Calvin/edgegate/compare/v2.3.2...v2.3.3
[2.3.2]: https://github.com/7Calvin/edgegate/compare/v2.3.1...v2.3.2
[2.3.1]: https://github.com/7Calvin/edgegate/compare/v2.3.0...v2.3.1
[2.3.0]: https://github.com/7Calvin/edgegate/compare/v2.2.2...v2.3.0
[2.2.2]: https://github.com/7Calvin/edgegate/compare/v2.2.1...v2.2.2
[2.2.1]: https://github.com/7Calvin/edgegate/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/7Calvin/edgegate/compare/v2.0.12...v2.2.0
[2.0.12]: https://github.com/7Calvin/edgegate/compare/v2.0.11...v2.0.12
[2.0.11]: https://github.com/7Calvin/edgegate/compare/v2.0.10...v2.0.11
[2.0.10]: https://github.com/7Calvin/edgegate/compare/v2.0.9...v2.0.10
[2.0.9]: https://github.com/7Calvin/edgegate/compare/v2.0.8...v2.0.9
[2.0.8]: https://github.com/7Calvin/edgegate/compare/v2.0.7...v2.0.8
[2.0.7]: https://github.com/7Calvin/edgegate/compare/v2.0.6...v2.0.7
[2.0.6]: https://github.com/7Calvin/edgegate/compare/v2.0.5...v2.0.6
[2.0.5]: https://github.com/7Calvin/edgegate/compare/v2.0.4...v2.0.5
[2.0.4]: https://github.com/7Calvin/edgegate/compare/v2.0.3...v2.0.4
[2.0.3]: https://github.com/7Calvin/edgegate/compare/v2.0.2...v2.0.3
[2.0.2]: https://github.com/7Calvin/edgegate/compare/v2.0.1...v2.0.2
[2.0.1]: https://github.com/7Calvin/edgegate/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/7Calvin/edgegate/releases/tag/v2.0.0
