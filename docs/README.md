# Proxy de borda — como funciona e como usar em um projeto

Modelo para uma VM com vários projetos Docker atrás de **um** nginx: ele é o único que publica 80/443, termina o HTTPS e encaminha cada hostname para o container certo. Os projetos não publicam portas nem carregam certificado.

| Documento | Para quê |
|---|---|
| [README da raiz](../README.md) | Subir do zero e operar (comandos) |
| Este arquivo | Desenho, decisões, como plugar um projeto, diagnóstico |
| [estudos.md](estudos.md) | O que ler, em ordem, para entender cada peça |

## Como funciona

O desenho abaixo é o de `PROVIDER=cloudflare`. Com `PROVIDER=hostinger`, o navegador fala direto com a VM; o resto é igual.

```
Navegador ──HTTPS──▶ Cloudflare (nuvem laranja) ──HTTPS :443──▶ VM
                                                                │
                                                  ┌─────────────▼─────────────┐
                                                  │ nginx (este projeto)      │
                                                  │ certificado *.SEU_DOMINIO │
                                                  └───┬─────────┬─────────┬───┘
                                    rede proxy-net    │         │         │   HTTP puro, interno
                                                      ▼         ▼         ▼
                                               projeto-web  projeto-api  outro-web ...
```

1. A Cloudflare recebe o HTTPS do navegador e abre uma **nova** conexão HTTPS com a VM (modo *Full (strict)*).
2. O nginx atende na 443 com o certificado, olha o hostname (`Host`) e escolhe o destino em `nginx/sites/<hostname>.conf`.
3. Do nginx para os containers é HTTP puro, dentro da rede Docker `proxy-net`, pelo **alias** de cada serviço.

## Provedores

O que depende do provedor está em três lugares; o resto é comum.

| Peça | `cloudflare` | `hostinger` |
|---|---|---|
| `nginx/providers/<PROVIDER>/http.conf` | IP real pelo `CF-Connecting-IP`; `$edge_allowed` só para os IPs dela | `$edge_allowed` para todos |
| `scripts/cert-issue.sh` | DNS-01, wildcard | HTTP-01 (webroot em `data/acme`), um nome por site; `--alpn` valida pela 443 (lego), para quando a 80 está ocupada |
| `scripts/setup.sh` | cria `cloudflare.ini` e baixa os IPs | só rede e pastas |

Para um provedor novo: criar `nginx/providers/<nome>/http.conf` (definindo `$edge_allowed`), aceitar o nome em `scripts/lib.sh` e tratar a emissão em `scripts/cert-issue.sh`.

**Trocar de provedor:** mudar o `PROVIDER`, rodar `scripts/setup.sh`, `docker compose up -d` e `scripts/cert-issue.sh`. Para o certbot gravar o novo desafio no lugar do antigo, apague antes o certificado: `docker compose run --rm --entrypoint certbot certbot delete --cert-name <CERT_NAME>`.

## Decisões

| Decisão | Por quê |
|---|---|
| Um projeto próprio na borda, dono das portas 80/443 | Só um processo ocupa a porta; nenhum projeto de aplicação deve ser dono dela |
| Rede `proxy-net` criada à mão (`external` em todos) | Projeto novo só se conecta à rede, sem editar o compose do nginx; a rede sobrevive ao nginx parado |
| Só o que é público entra na `proxy-net` | Banco, Redis, filas ficam nas redes privadas de cada projeto e nunca são alcançáveis pelo proxy |
| **Alias único** por serviço (`<projeto>-<servico>[-dev]`) | Vários projetos têm serviços chamados `api`/`web`; com o mesmo nome na mesma rede o Docker alterna entre eles |
| Um arquivo por site + `snippets/` | Previsível e fácil de revisar; `snippets/site.conf` concentra o que vale para todos |
| `resolver` + variável no `proxy_pass` (`set $upstream`) | O nginx sobe mesmo com um container parado: só aquele site dá 502 |
| `cloudflare`: DNS-01 e certificado wildcard | Um certificado para todos os subdomínios, sem depender da porta 80 |
| `hostinger`: HTTP-01 e um certificado com os nomes dos sites | Não guarda na VM nenhuma chave do DNS; wildcard exigiria DNS-01 |
| `hostinger --alpn`: TLS-ALPN-01 com o lego, pela 443 | Para a VM em que a 80 já tem dono. O nginx precisa parar na emissão (a 443 é dele); por isso o script só emite quando falta menos de 30 dias ou entrou site novo |
| nginx com `cap_drop: ALL` e quatro capacidades de volta | O processo mestre só precisa trocar de usuário e abrir 80/443 |
| Certificado do certbot tem prioridade sobre o do lego | Ao passar do `--alpn` para o HTTP-01 basta emitir; o `select-cert` troca sozinho |
| Sem certificado ainda: sobe com um autoassinado provisório | O nginx nunca deixa de subir por falta de arquivo; com a Cloudflare em *Full* já funciona |
| `cert-watch` recarrega quando o certificado muda | Renovação aplicada em até 5 min, sem `docker.sock` montado |
| `cloudflare`: sites só aceitam conexões dos IPs dela | Ninguém contorna a Cloudflare (e o WAF dela) pelo IP da VM |
| HSTS dos upstreams escondido; HSTS decidido em `snippets/hsts.conf` | Aplicações mandam HSTS de 1 ano sozinhas; quem decide é a borda |
| No dev, `ports` dos projetos só em `127.0.0.1`; no staging, sem `ports` | No PC o dev continua em `localhost`; na VM nada fica exposto nem briga com o nginx |

## Convenções

- **Hostname de um nível só**: `projeto-api.SEU_DOMINIO`, nunca `api.projeto.SEU_DOMINIO`. O wildcard `*.SEU_DOMINIO` (e o certificado gratuito da Cloudflare) não cobre dois níveis. Com `hostinger` não há esse limite, mas manter o padrão facilita migrar.
- **Alias** `<projeto>-<servico>` no staging e `<projeto>-<servico>-dev` no dev. Enquanto só existir o dev na VM, o hostname sem sufixo pode apontar para o alias `-dev`; quando o staging chegar, troca só o arquivo do site.
- URL que o navegador usa é sempre `https://<hostname>`, sem porta.

Mantenha aqui a tabela do que está publicado:

| Hostname | Serviço | Alias na `proxy-net` | Porta interna |
|---|---|---|---|
| `exemplo.SEU_DOMINIO` | front do exemplo | `exemplo-web` | 80 |

## Plugar um projeto

1. **DNS**: registro A `<hostname>` → IP da VM (com `cloudflare`, com o proxy ligado, nuvem laranja).
2. **Compose do projeto**, no serviço público:

   ```yaml
   services:
     api:
       # sem "ports" no staging; no dev, só "127.0.0.1:3000:3000"
       networks:
         projeto-net:                 # rede privada do projeto (banco etc.)
         proxy-net:
           aliases: [projeto-api]     # nome que o nginx usa
   networks:
     projeto-net:
       external: true
     proxy-net:
       external: true
   ```

3. **Site**: `scripts/new-site.sh projeto-api.SEU_DOMINIO projeto-api:3000 api` (tipos: `web`, `api`, `s3`).
4. `scripts/reload.sh && scripts/test-sites.sh projeto`. Com `hostinger`, em seguida `scripts/cert-issue.sh`, para o hostname entrar no certificado.
5. **Aplicação**: URLs públicas com `https://` (CORS, URL pública, `VITE_API_URL`...). Atrás do proxy, a aplicação precisa confiar nos `X-Forwarded-*` vindos de rede privada para enxergar o IP do visitante e o esquema `https`:
   - Express/Nest: `app.set('trust proxy', 'loopback, linklocal, uniquelocal')`
   - ASP.NET: `UseForwardedHeaders` como primeiro middleware, com `KnownNetworks` das redes privadas
   - Vite (dev): `server.allowedHosts` com o hostname
6. Atualizar a tabela de convenções acima.

Cuidados por tipo:

- **Storage S3**: subdomínio próprio. A URL assinada inclui host e caminho; o proxy repassa os dois intactos, e a URL pública configurada na aplicação tem que ser exatamente `https://<hostname>`.
- **Front buildado (Vite)**: `VITE_API_URL` entra no build: mudou, reconstrua a imagem.
- **Upload grande**: `client_max_body_size` no arquivo do site (padrão global: 10 MB).

## Diagnóstico

Os erros 521 a 526 só existem com `cloudflare`.

| Sintoma | Causa provável | Onde olhar |
|---|---|---|
| **521** da Cloudflare | Nada escuta na 443 (nginx parado ou firewall) | `docker compose ps`, `ss -ltn \| grep 443` |
| **522** | Cloudflare não alcança a VM (timeout) | Firewall do provedor |
| **525** | Handshake TLS recusado: hostname sem arquivo em `sites/` | `nginx/sites/`, `server_name` |
| **526** | Certificado inválido para *Full (strict)*: provisório, de staging, vencido ou de outro domínio | `scripts/cert-status.sh`, log do nginx |
| **502** do nginx | Container parado, alias/porta errados ou fora da `proxy-net` | `scripts/test-sites.sh`, `docker network inspect proxy-net` |
| **504** | Aplicação lenta | `proxy_read_timeout` no site |
| **413** | Upload maior que `client_max_body_size` | Arquivo do site |
| **429** | Rate limit (`per_ip` ou `login`) | `burst` no site, zonas no `nginx.conf` |
| **444** / conexão fechada | (`cloudflare`) Acesso sem passar por ela (IP direto ou nuvem cinza) | `snippets/site.conf`; para depurar, comente o `if` |
| **403** do Vite "host not allowed" | Hostname fora do `allowedHosts` | `vite.config.ts` / variável do projeto |
| Erro de CORS | Origem configurada difere do `Origin` real (inclui `https`) | `.env` da API |
| Conteúdo misto | Página https chamando `http://` | `VITE_API_URL`, URL pública do storage |
| URL assinada do S3 dá 403 | Host ou caminho alterados, ou URL pública diferente do host usado | Site do s3, `.env` da API |
| Certificado renovado e o site segue com o antigo | `cert-watch` não rodou ainda (até `CERT_WATCH_INTERVAL`) | `docker compose logs nginx \| grep cert-watch` |
| `certbot` reclama de "unsafe permissions" | `cloudflare.ini` aberto demais | `chmod 600 secrets/cloudflare.ini` |
| Emissão falha com "Timeout during connect" | (`hostinger`) Porta 80 fechada no firewall ou presa por outro serviço | `ss -ltn`, firewall do provedor |
| Emissão falha com "NXDOMAIN" ou IP errado | (`hostinger`) Algum `server_name` de `nginx/sites/` sem registro A. Um só derruba o certificado inteiro | DNS de cada hostname |
| Navegador diz que o certificado não vale para o site novo | (`hostinger`) Site criado depois da emissão | `scripts/cert-issue.sh` (`--alpn` se a 80 está ocupada) |
| `--alpn` falha com "address already in use" | Outro serviço usa a 443 do host (o nginx do proxy é parado pelo script) | `ss -ltn \| grep 443` |
| `--alpn` falha na validação | 443 fechada no firewall do provedor, ou DNS do hostname fora da VM | firewall, `dig <hostname>` |
| Certificado do lego perto de vencer | Nada renova sozinho nesse modo | agendar `scripts/cert-issue.sh --alpn` (cron semanal) |
