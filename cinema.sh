#!/usr/bin/env bash
# =============================================================================
# cinema.sh — manage the LAN-only private streaming stack.
# SPDX-License-Identifier: MIT
#
# Commands :
#   start                 Démarre toute la stack
#   stop                  Arrête proprement
#   restart               Redémarre (stop + start)
#   status                État des conteneurs + URL d'accès
#   logs [service]        Suit les logs (tous, ou jellyfin/authelia/caddy)
#   update                Pull les dernières images et relance
#   backup                Sauvegarde config + db Authelia (pas les médias)
#   user-add <login>      Crée un utilisateur Authelia (mot de passe + TOTP)
#   user-passwd <login>   Change le mot de passe d'un utilisateur
#   user-rm <login>       Supprime un utilisateur
#   init-secrets          (auto au premier start) génère les secrets Authelia
#   doctor                Vérifications rapides (docker, .env, config)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

COMPOSE="docker compose"
ENV_FILE="$SCRIPT_DIR/.env"
AUTHELIA_USERS="$SCRIPT_DIR/config/authelia/users_database.yml"
AUTHELIA_SECRETS="$SCRIPT_DIR/config/authelia/secrets"
BACKUP_DIR="$SCRIPT_DIR/backups"

# --- couleurs ---------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RED="\033[31m"; C_GREEN="\033[32m"; C_YEL="\033[33m"
    C_BLU="\033[34m"; C_BOLD="\033[1m"; C_RESET="\033[0m"
else
    C_RED=; C_GREEN=; C_YEL=; C_BLU=; C_BOLD=; C_RESET=
fi
info()  { echo -e "${C_BLU}▶${C_RESET} $*"; }
ok()    { echo -e "${C_GREEN}✓${C_RESET} $*"; }
warn()  { echo -e "${C_YEL}!${C_RESET} $*" >&2; }
fail()  { echo -e "${C_RED}✗${C_RESET} $*" >&2; exit 1; }

# --- helpers ----------------------------------------------------------------
need_cmd() {
    command -v "$1" >/dev/null 2>&1 || fail "Commande manquante : $1"
}
ensure_docker() {
    need_cmd docker
    docker compose version >/dev/null 2>&1 \
        || fail "Plugin 'docker compose' non détecté. Installe docker-compose-plugin."
}
ensure_env() {
    if [[ ! -f "$ENV_FILE" ]]; then
        warn ".env absent, je copie .env.example"
        cp "$SCRIPT_DIR/.env.example" "$ENV_FILE"
        warn "→ Édite $ENV_FILE puis relance."
        exit 1
    fi
}
gen_secret() {
    # 64 bytes base64url, pas de padding
    head -c 64 /dev/urandom | base64 | tr -d '=\n' | tr '+/' '-_'
}

# --- commandes --------------------------------------------------------------
cmd_init_secrets() {
    mkdir -p "$AUTHELIA_SECRETS"
    for f in jwt session storage; do
        if [[ ! -s "$AUTHELIA_SECRETS/$f" ]]; then
            gen_secret > "$AUTHELIA_SECRETS/$f"
            chmod 600 "$AUTHELIA_SECRETS/$f"
            ok "Secret généré : $f"
        fi
    done
}

cmd_start() {
    ensure_docker; ensure_env
    cmd_init_secrets
    info "Démarrage de la stack cinema…"
    $COMPOSE up -d
    sleep 2
    cmd_status
    echo
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    ok "Ouvre https://${CINEMA_HOST:-cinema.lan} sur un appareil du LAN."
    echo "  Si le nom de domaine n'est pas résolu, ajoute une ligne dans /etc/hosts"
    echo "  des clients (ou ton DNS local) :"
    local ip
    ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    echo "    $ip  ${CINEMA_HOST:-cinema.lan}"
}

cmd_stop() {
    ensure_docker
    info "Arrêt…"
    $COMPOSE down
    ok "Stoppé."
}

cmd_restart() {
    cmd_stop
    cmd_start
}

cmd_status() {
    ensure_docker
    $COMPOSE ps
}

cmd_logs() {
    ensure_docker
    if [[ -n "${1:-}" ]]; then
        $COMPOSE logs -f --tail=200 "$1"
    else
        $COMPOSE logs -f --tail=100
    fi
}

cmd_update() {
    ensure_docker
    info "Pull des dernières images…"
    $COMPOSE pull
    info "Relance…"
    $COMPOSE up -d
    ok "Mis à jour."
}

cmd_backup() {
    mkdir -p "$BACKUP_DIR"
    local stamp
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    local out="$BACKUP_DIR/cinema-$stamp.tar.gz"
    info "Sauvegarde → $out"
    tar --exclude='data/jellyfin-cache' \
        --exclude='backups' \
        -czf "$out" config data .env 2>/dev/null || true
    ok "$(du -h "$out" | cut -f1)  archivé"
}

cmd_user_add() {
    local login="${1:-}"
    [[ -n "$login" ]] || fail "Usage: cinema.sh user-add <login>"
    ensure_docker
    # Demander mot de passe sans l'afficher
    local pass pass2
    read -r -s -p "Mot de passe pour '$login' : " pass; echo
    read -r -s -p "Confirmer : " pass2; echo
    [[ "$pass" == "$pass2" ]] || fail "Mots de passe différents."
    [[ ${#pass} -ge 12 ]] || fail "Mot de passe trop court (12+ caractères)."

    # Hash argon2id via image Authelia
    info "Hash du mot de passe (argon2id)…"
    local hash
    hash=$(docker run --rm authelia/authelia:4.38 \
        authelia crypto hash generate argon2 --password "$pass" --iterations 3 \
        --memory 65536 --parallelism 4 --salt-length 16 --key-length 32 \
        2>/dev/null | awk '/Digest: /{print $2}')
    [[ -n "$hash" ]] || fail "Hash impossible. La commande Authelia a échoué."

    read -r -p "Email (facultatif) : " email
    read -r -p "Nom complet (facultatif) : " display
    display="${display:-$login}"

    python3 - "$login" "$hash" "$email" "$display" "$AUTHELIA_USERS" <<'PYEOF'
import sys, yaml, pathlib
login, h, email, disp, path = sys.argv[1:]
p = pathlib.Path(path)
data = yaml.safe_load(p.read_text()) or {"users": {}}
data.setdefault("users", {})
data["users"][login] = {
    "displayname": disp,
    "password": h,
    "email": email or f"{login}@cinema.lan",
    "groups": ["users"],
}
p.write_text(yaml.safe_dump(data, sort_keys=False))
PYEOF
    ok "Utilisateur '$login' créé."
    warn "Au premier login, Authelia proposera de configurer le 2FA TOTP (scanne le QR avec Aegis / Google Authenticator)."
}

cmd_user_passwd() {
    local login="${1:-}"
    [[ -n "$login" ]] || fail "Usage: cinema.sh user-passwd <login>"
    cmd_user_add "$login"  # le script écrase l'utilisateur existant
}

cmd_user_rm() {
    local login="${1:-}"
    [[ -n "$login" ]] || fail "Usage: cinema.sh user-rm <login>"
    python3 - "$login" "$AUTHELIA_USERS" <<'PYEOF'
import sys, yaml, pathlib
login, path = sys.argv[1:]
p = pathlib.Path(path)
data = yaml.safe_load(p.read_text()) or {"users": {}}
if login in data.get("users", {}):
    del data["users"][login]
    p.write_text(yaml.safe_dump(data, sort_keys=False))
    print("supprimé")
else:
    print("inconnu", file=sys.stderr)
    sys.exit(1)
PYEOF
}

cmd_doctor() {
    local ok=true
    echo "— Docker —"
    if command -v docker >/dev/null 2>&1; then
        ok "docker $(docker --version | awk '{print $3}' | tr -d ,)"
        if docker compose version >/dev/null 2>&1; then
            ok "docker compose: $(docker compose version --short 2>/dev/null || echo ok)"
        else
            warn "'docker compose' plugin non détecté"; ok=false
        fi
    else
        warn "docker absent"; ok=false
    fi

    echo "— Fichiers —"
    [[ -f .env ]] && ok ".env présent" || { warn ".env absent"; ok=false; }
    [[ -d config/caddy ]] && ok "config/caddy" || ok=false
    [[ -d config/authelia ]] && ok "config/authelia" || ok=false

    echo "— Secrets Authelia —"
    for f in jwt session storage; do
        if [[ -s "$AUTHELIA_SECRETS/$f" ]]; then
            ok "$f ($(wc -c < "$AUTHELIA_SECRETS/$f") bytes)"
        else
            warn "$f manquant (généré au premier start)"
        fi
    done

    echo "— Utilisateurs —"
    if command -v python3 >/dev/null; then
        python3 -c "
import yaml,sys
d=yaml.safe_load(open('$AUTHELIA_USERS').read()) or {}
n=len((d.get('users') or {}))
print(f'  {n} utilisateur(s)')"
    fi

    $ok && echo -e "${C_GREEN}${C_BOLD}Système OK.${C_RESET}" \
        || { echo -e "${C_RED}${C_BOLD}Problèmes détectés.${C_RESET}"; exit 1; }
}

cmd_help() {
    sed -n '1,/^# ===/p;/^# Commands/,/^# ===/p' "$0" | sed -n '/Commands/,/^# ==/p'
}

# --- routing ----------------------------------------------------------------
cmd="${1:-help}"; shift || true
case "$cmd" in
    start)        cmd_start        "$@" ;;
    stop)         cmd_stop         "$@" ;;
    restart)      cmd_restart      "$@" ;;
    status)       cmd_status       "$@" ;;
    logs)         cmd_logs         "$@" ;;
    update)       cmd_update       "$@" ;;
    backup)       cmd_backup       "$@" ;;
    user-add)     cmd_user_add     "$@" ;;
    user-passwd)  cmd_user_passwd  "$@" ;;
    user-rm)      cmd_user_rm      "$@" ;;
    init-secrets) cmd_init_secrets "$@" ;;
    doctor)       cmd_doctor       "$@" ;;
    help|-h|--help) cmd_help ;;
    *) fail "Commande inconnue : $cmd. Essaie: cinema.sh help" ;;
esac
