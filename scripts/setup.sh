#!/bin/sh
# Prepara a VM para o proxy. Idempotente: pode rodar quantas vezes quiser.
#   - rede proxy-net
#   - pastas data/ e secrets/
#   - .env a partir do modelo (sem sobrescrever)
#   - só com PROVIDER=cloudflare: secrets/cloudflare.ini e as listas de IP, se não existirem
# Escolha o PROVIDER no .env e rode de novo se trocar.
. "$(dirname "$0")/lib.sh"

if docker network inspect proxy-net >/dev/null 2>&1; then
    info "rede proxy-net já existe"
else
    info "criando a rede proxy-net"
    docker network create proxy-net >/dev/null
fi

mkdir -p data/letsencrypt data/acme data/lego secrets
chmod 700 secrets

if [ ! -f .env ]; then
    cp .env.example .env
    info ".env criado a partir do .env.example (revise LETSENCRYPT_EMAIL e as portas)"
fi

# O .env pode ter acabado de ser criado: lê o PROVIDER de novo
# shellcheck disable=SC1091
. ./.env
PROVIDER="${PROVIDER:-cloudflare}"
info "provedor: $PROVIDER"

if [ "$PROVIDER" = cloudflare ]; then
    if [ ! -f secrets/cloudflare.ini ]; then
        cp certbot/cloudflare.ini.example secrets/cloudflare.ini
        warn "secrets/cloudflare.ini criado com valor de exemplo: cole o token da Cloudflare antes de emitir o certificado"
    fi
    # O certbot se recusa a usar o arquivo se outros usuários puderem ler
    chmod 600 secrets/cloudflare.ini

    if [ ! -s nginx/snippets/cloudflare-geo.conf ] || [ ! -s nginx/snippets/cloudflare-realip.conf ]; then
        "$ROOT/scripts/update-cloudflare-ips.sh" --no-reload
    fi
fi

info "pronto. Próximo passo: docker compose up -d --build"
