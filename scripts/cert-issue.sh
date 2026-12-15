#!/bin/sh
# Emite o certificado, do jeito que o PROVIDER do .env pede:
#   cloudflare  wildcard <CERT_NAME> + *.<CERT_NAME>, desafio DNS-01
#   hostinger   um certificado com os hostnames de nginx/sites/, desafio HTTP-01
#               (o DNS de todos tem que apontar para a VM, a porta 80 aberta e o nginx no ar)
#   hostinger + --alpn   o mesmo certificado, mas validado pela porta 443 (TLS-ALPN-01, cliente lego).
#               Para quando a 80 do host está ocupada por outro serviço. Se o certificado ainda vale
#               por mais de 30 dias e cobre os sites, não faz nada; senão para o nginx por alguns
#               segundos (a 443 precisa estar livre), emite e sobe de novo. Pode rodar a cada semana.
#
#   scripts/cert-issue.sh --staging   teste (limites folgados, certificado NÃO confiável)
#   scripts/cert-issue.sh             real
#   scripts/cert-issue.sh --alpn      real, pela 443 (com --staging, teste; com --force, reemite já)
#
# Comece SEMPRE pelo --staging: erro repetido no real bloqueia a emissão por horas.
# Ao emitir o real por cima de um de staging, o de staging é apagado antes.
# Com hostinger, rode de novo ao criar ou remover um site.
# O nginx percebe o arquivo novo em até CERT_WATCH_INTERVAL segundos e recarrega.
. "$(dirname "$0")/lib.sh"

staging=0; alpn=0; force=0
for arg in "$@"; do
    case "$arg" in
        --staging) staging=1 ;;
        --alpn) alpn=1 ;;
        --force) force=1 ;;
        *) die "opção desconhecida: $arg (use --staging, --alpn, --force)" ;;
    esac
done
[ "$alpn" = 0 ] || [ "$PROVIDER" = hostinger ] || die "--alpn só vale com PROVIDER=hostinger"

if [ -z "${LETSENCRYPT_EMAIL:-}" ]; then
    [ "$alpn" = 0 ] || die "--alpn precisa de LETSENCRYPT_EMAIL no .env"
    warn "sem LETSENCRYPT_EMAIL: o Let's Encrypt não avisa se a renovação falhar (confira com scripts/cert-status.sh)"
fi
if [ "$PROVIDER" = cloudflare ]; then
    [ -f secrets/cloudflare.ini ] || die "falta secrets/cloudflare.ini (rode scripts/setup.sh)"
    if grep -q 'COLE_O_TOKEN_AQUI' secrets/cloudflare.ini; then
        die "secrets/cloudflare.ini ainda tem o valor de exemplo: cole o token da API da Cloudflare"
    fi
else
    hosts="$(site_hosts)"
    [ -n "$hosts" ] || die "nenhum site em nginx/sites/: crie com scripts/new-site.sh antes de emitir"
    if [ "$alpn" = 0 ]; then
        nginx_running || die "o desafio HTTP-01 é respondido pelo nginx: docker compose up -d antes"
        [ "${HTTP_PORT:-80}" = 80 ] || warn "HTTP_PORT=$HTTP_PORT: o Let's Encrypt só valida pela porta 80"
    fi
    mkdir -p data/acme data/lego
fi

if [ "$alpn" = 1 ]; then
    # Servidor ACME: o do Let's Encrypt (ou o de teste); ACME_SERVER troca (testes com Pebble)
    if [ -n "${ACME_SERVER:-}" ]; then server="$ACME_SERVER"
    elif [ "$staging" = 1 ]; then server=letsencrypt-staging
    else server=letsencrypt
    fi
    # O teste (--staging) grava em outra pasta: o nginx só carrega o certificado de data/lego/certificates/
    if [ "$staging" = 1 ]; then store=/data/staging; else store=/data; fi

    # Precisa emitir? Sim se não há certificado, se vence em menos de 30 dias ou se falta algum site.
    # Os arquivos do lego pertencem ao root: a conferência roda dentro de um container (imagem do nginx)
    precisa=1; existe=0
    if [ "$staging" = 0 ]; then
        estado="$(docker compose run --rm --no-deps -T --entrypoint sh nginx -c '
            crt="$(ls /etc/lego/certificates/*.crt 2>/dev/null | grep -v "\.issuer\.crt$" | head -1)"
            [ -n "$crt" ] || { echo none; exit 0; }
            san="$(openssl x509 -in "$crt" -noout -ext subjectAltName)"
            for h in "$@"; do echo "$san" | grep -q "DNS:$h\b" || { echo renew; exit 0; }; done
            openssl x509 -in "$crt" -noout -checkend $((30 * 86400)) >/dev/null && echo ok || echo renew
        ' sh $hosts 2>/dev/null | tail -1)"
        [ "$estado" = none ] || existe=1
        if [ "$estado" = ok ] && [ "$force" = 0 ]; then precisa=0; fi
    fi
    if [ "$precisa" = 0 ]; then
        info "o certificado vale por mais de 30 dias e cobre $(echo $hosts): nada a fazer (--force reemite)"
        exit 0
    fi

    # A validação usa a 443 do host: se o nginx estiver no ar, para e sobe de novo ao terminar
    religar=0
    if nginx_running; then
        info "parando o nginx (a 443 precisa estar livre para a validação)"
        docker compose stop nginx
        religar=1
    fi
    trap '[ "$religar" = 0 ] || docker compose start nginx' EXIT

    set -- run --path "$store" --server "$server" --email "$LETSENCRYPT_EMAIL" --accept-tos --tls
    for h in $hosts; do set -- "$@" --domains "$h"; done
    [ "$existe" = 0 ] || set -- "$@" --renew-force
    info "emitindo certificado para $(echo $hosts) pela 443 ($([ "$staging" = 1 ] && echo staging || echo REAL))"
    # shellcheck disable=SC2086
    docker run --rm ${ACME_DOCKER_ARGS:-} \
        -p "${HTTPS_BIND:-0.0.0.0}:${HTTPS_PORT:-443}:443" \
        -v "$ROOT/data/lego:/data" \
        "goacme/lego:${LEGO_VERSION:-v5.10.3}" "$@"
    info "certificado gravado em data/lego/$([ "$staging" = 1 ] && echo staging/)certificates/"
    exit 0
fi

certbot() {
    docker compose run --rm --no-deps -T --entrypoint certbot certbot "$@"
}

renewal="data/letsencrypt/renewal/$CERT_NAME.conf"
if [ "$staging" = 0 ] && [ -f "$renewal" ] && grep -q 'acme-staging' "$renewal"; then
    info "existe um certificado de staging para $CERT_NAME: apagando antes de emitir o real"
    certbot delete --non-interactive --cert-name "$CERT_NAME"
fi

set -- certonly --non-interactive \
    --cert-name "$CERT_NAME" \
    --agree-tos --no-eff-email \
    --keep-until-expiring
if [ -n "${LETSENCRYPT_EMAIL:-}" ]; then
    set -- "$@" -m "$LETSENCRYPT_EMAIL"
else
    set -- "$@" --register-unsafely-without-email
fi
if [ "$PROVIDER" = cloudflare ]; then
    set -- "$@" --dns-cloudflare \
        --dns-cloudflare-credentials /secrets/cloudflare.ini \
        --dns-cloudflare-propagation-seconds 30 \
        -d "$CERT_NAME" -d "*.$CERT_NAME"
    covered="$CERT_NAME e *.$CERT_NAME"
else
    # Lista de domínios mudou (site novo ou removido): reemite com a lista atual
    set -- "$@" --webroot -w /var/www/acme --expand --renew-with-new-domains
    for h in $hosts; do set -- "$@" -d "$h"; done
    covered="$(echo $hosts)"
fi
[ "$staging" = 1 ] && set -- "$@" --staging

info "emitindo certificado para $covered ($([ "$staging" = 1 ] && echo staging || echo REAL))"
certbot "$@"

info "certificado em data/letsencrypt/live/$CERT_NAME/"
info "o nginx recarrega sozinho em até ${CERT_WATCH_INTERVAL:-300}s; para já: docker compose restart nginx"
