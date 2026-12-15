# nginx — proxy de borda (boilerplate)

Modelo de proxy de borda para uma VM com vários projetos Docker: **um** nginx recebe 80/443, termina o HTTPS com um certificado do Let's Encrypt e encaminha cada hostname para o container certo pela rede Docker `proxy-net`. Os projetos não publicam portas nem carregam certificado.

```
Navegador ─HTTPS─▶ [Cloudflare] ─HTTPS─▶ nginx (:443) ─HTTP, rede proxy-net─▶ projeto-web:80
                                                                              projeto-api:3000 ...
```

## Provedor

`PROVIDER` no `.env` diz quem cuida do DNS e o que há na frente da VM:

| | `cloudflare` (padrão) | `hostinger` |
|---|---|---|
| Para quem | DNS na Cloudflare, nuvem laranja | DNS apontando direto para a VM (Hostinger ou outro), sem CDN |
| Certificado | wildcard `<CERT_NAME>` + `*.<CERT_NAME>`, DNS-01 | os hostnames de `nginx/sites/`, HTTP-01 pela porta 80 |
| Segredo na VM | token de DNS em `secrets/cloudflare.ini` | nenhum |
| Quem chega aos sites | só os IPs da Cloudflare | qualquer um |
| Site novo | o wildcard já cobre | rodar `scripts/cert-issue.sh` de novo (`--alpn` se a 80 estiver ocupada) |

Desenho, decisões, como plugar um projeto e diagnóstico: [docs/](docs/README.md).

## Começar um projeto a partir daqui

```bash
cp -r nginx-boilerplate ~/projects/nginx && cd ~/projects/nginx
rm -rf .git && git init
cp .env.example .env          # e escolha o PROVIDER
scripts/setup.sh              # rede proxy-net, pastas e o que o provedor pedir (idempotente)
```

1. `.env`: `PROVIDER`, `CERT_NAME` (seu domínio), `LETSENCRYPT_EMAIL` e as portas. Para testar sem derrubar nada: `HTTP_BIND=127.0.0.1`, `HTTP_PORT=8010`, `HTTPS_BIND=127.0.0.1`, `HTTPS_PORT=8011`.
2. `docker compose up -d --build`. Sobe com um certificado **autoassinado provisório** (aviso no log): com a Cloudflare em *Full* já funciona; sem CDN o navegador avisa até o real existir.
3. Para cada hostname: `scripts/new-site.sh <hostname> <alias:porta> [web|api|s3]` e plugar o projeto ([como](docs/README.md#plugar-um-projeto)).
4. `scripts/reload.sh && scripts/test-sites.sh`.

Daqui em diante depende do provedor.

**`cloudflare`**

5. Certificado real: token em `secrets/cloudflare.ini` (Zone → DNS → Edit, só na zona), `scripts/cert-issue.sh --staging`, depois `scripts/cert-issue.sh`. Cloudflare em **Full (strict)**.
6. Virada: no `.env`, `0.0.0.0` e portas 80/443; `docker compose up -d`.

**`hostinger`** (a virada vem antes do certificado: o Let's Encrypt precisa chegar à porta 80, ou à 443 com `--alpn`)

5. DNS: um registro A por hostname apontando para a VM. Portas 80 e 443 liberadas no firewall.
6. Virada: no `.env`, `0.0.0.0` e portas 80/443; `docker compose up -d`.
7. Certificado real: `scripts/cert-issue.sh --staging`, depois `scripts/cert-issue.sh`.

**`hostinger` com a porta 80 do host ocupada por outro serviço** (HTTP-01 impossível): valide pela 443.
Deixe a 80 do proxy parada em loopback (`HTTP_BIND=127.0.0.1`, `HTTP_PORT=<livre>`) e use `scripts/cert-issue.sh --alpn`
(`--staging` primeiro). Ele usa o cliente `lego` (TLS-ALPN-01): para o nginx por alguns segundos, valida, emite e sobe de novo.
Se o certificado ainda vale por mais de 30 dias e cobre os sites, não faz nada; por isso pode rodar toda semana (cron).
Sem renovação automática pelo certbot nesse modo: **agende o `--alpn`**. Quando a 80 ficar livre, passe para o HTTP-01 normal
(`scripts/cert-issue.sh`): o certificado do certbot passa a valer no lugar do do lego.

## Dia a dia

| Quero | Comando |
|---|---|
| Validar a config | `scripts/check.sh` |
| Aplicar mudança num site | `scripts/reload.sh` (valida antes; config inválida não entra) |
| Testar todos os sites por dentro | `scripts/test-sites.sh [filtro]` |
| Projeto novo | `scripts/new-site.sh <hostname> <alias:porta> [web\|api\|s3]` |
| Ver certificados / testar renovação | `scripts/cert-status.sh [--dry-run]` |
| Atualizar IPs da Cloudflare (só `cloudflare`) | `scripts/update-cloudflare-ips.sh` (poucas vezes por ano) |
| Logs | `docker compose logs -f nginx` |

## O que acontece sozinho

- **Renovação**: o `certbot` roda `renew` a cada 12h (só renova o que vence em menos de 30 dias).
- **Recarga**: o `cert-watch`, dentro do container do nginx, confere o certificado a cada `CERT_WATCH_INTERVAL` segundos e recarrega quando ele muda. Sem `docker.sock`.
- **Container de destino parado**: só aquele site responde 502 (página amigável, ou JSON nas APIs); o nginx continua no ar.

## Estrutura

```
compose.yaml          nginx (imagem própria, config por volume) + certbot (renovação)
nginx/providers/      o que muda por PROVIDER: IP real do visitante e quem pode entrar
Dockerfile            nginx oficial + openssl + scripts de certificado
docker/               select-cert (qual certificado usar), cert-watch (recarga na renovação)
nginx/nginx.conf      global: logs, gzip, rate limit, realip, geo da Cloudflare, timeouts
nginx/conf.d/         00-default: /healthz, 80 → 443 para todo host, recusa host desconhecido na 443
nginx/snippets/       site.conf (comum a todo site), proxy, tls, ssl, headers, hsts, erros
nginx/sites/          UM arquivo por hostname (gerados por scripts/new-site.sh)
nginx/errors/         páginas 50x/429 (HTML e JSON)
scripts/              operação (tabela acima)
certbot/              modelo do cloudflare.ini
secrets/  data/       fora do git: token da Cloudflare, certificados, conta ACME e desafios HTTP-01
```

## Segurança, em uma linha cada

- `cloudflare`: só conexões vindas dos IPs dela chegam aos sites (`snippets/site.conf`); o resto leva 444. Ninguém contorna a Cloudflare pelo IP da VM.
- `hostinger`: não há CDN nem WAF na frente e o IP da VM é público. Contam o rate limit, o fail2ban e não publicar porta nos projetos.
- Hostname desconhecido nem recebe certificado (`ssl_reject_handshake`).
- TLS 1.2/1.3, perfil *intermediate* da Mozilla. HSTS desligado até tudo estar estável em https (`snippets/hsts.conf`).
- Rate limit por IP real nas APIs (429). Há uma zona `login`, mais apertada, para usar no `location` de autenticação de cada site.
- `secrets/` com `chmod 600`; nada de `docker.sock` montado.
- O container do nginx roda sem privilégios extras (`no-new-privileges`, só as 4 capacidades de que precisa).
- Rota que só outro container deve chamar (webhook, métricas) não é publicada: bloqueie no site com `location = /caminho { return 404; }`, antes do `location` geral.

## Backup

`data/letsencrypt/` (conta ACME + certificados; pertence ao root, use `sudo tar`) e `secrets/`. Sem eles dá para emitir de novo, mas cuidado com os [limites](https://letsencrypt.org/docs/rate-limits/).
