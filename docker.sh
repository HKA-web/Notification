#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Notification Module Docker Installer & Management Script (1-Click Ready)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARENT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$SCRIPT_DIR"

export DOCKER_BUILDKIT=1
export COMPOSE_DOCKER_CLI_BUILD=1

ENV_FILE=".env"
ENV_EXAMPLE=".env.docker.example"
NTFY_CFG="engine/ntfy/server.docker.yml"
NTFY_CFG_EXAMPLE="engine/ntfy/server.docker.example.yml"
CORE_ENV="$PARENT_DIR/.env"
CORE_YAML="$PARENT_DIR/microservice.docker.yaml"
DEFAULT_NETWORK="microservice_net"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

check_prerequisites() {
    if ! command -v docker >/dev/null 2>&1; then
        error "Docker tidak ditemukan. Silakan install Docker Engine terlebih dahulu."
        exit 1
    fi
    if ! docker info >/dev/null 2>&1; then
        error "Docker daemon tidak berjalan atau user tidak memiliki akses."
        exit 1
    fi
    if ! docker compose version >/dev/null 2>&1; then
        error "Docker Compose v2 ('docker compose') tidak ditemukan."
        exit 1
    fi
    if [[ ! -f "$CORE_ENV" || ! -f "$CORE_YAML" ]]; then
        error "Konfigurasi core ($CORE_ENV / $CORE_YAML) belum ada."
        error "Jalankan core microservice terlebih dahulu: cd .. && ./docker.sh"
        exit 1
    fi
}

load_env() {
    if [[ -f "$ENV_FILE" ]]; then
        set -a
        # shellcheck disable=SC1090
        source "$ENV_FILE"
        set +a
    fi
}

check_core_network_and_image() {
    local net_name="${DOCKER_NETWORK:-$DEFAULT_NETWORK}"
    if ! docker network inspect "$net_name" >/dev/null 2>&1; then
        error "Shared network '$net_name' belum tersedia."
        error "Jalankan core microservice terlebih dahulu: cd .. && ./docker.sh"
        exit 1
    fi
    if ! docker image inspect microservice-core:latest >/dev/null 2>&1; then
        info "Image 'microservice-core:latest' belum ada, membangun dari core..."
        docker build -t microservice-core:latest "$PARENT_DIR"
    fi
}

init_configs() {
    if [[ ! -f "$ENV_FILE" ]]; then
        if [[ ! -f "$ENV_EXAMPLE" ]]; then
            error "Template $ENV_EXAMPLE tidak ditemukan."
            exit 1
        fi
        info "Membuat $ENV_FILE dari $ENV_EXAMPLE..."
        cp "$ENV_EXAMPLE" "$ENV_FILE"

        # Auto-detect Firebase JSON if default file is not present
        local default_fb="hkagroup-a5c39-firebase-adminsdk-fbsvc-446b184b47.json"
        if [[ ! -f "engine/ntfy/$default_fb" ]]; then
            local found_fb
            found_fb="$(find engine/ntfy -maxdepth 1 -name '*firebase-adminsdk*.json' -printf '%f\n' | head -n 1 || true)"
            if [[ -n "$found_fb" ]]; then
                sed -i.bak "s|^NTFY_FIREBASE_KEY_FILE=.*|NTFY_FIREBASE_KEY_FILE=${found_fb}|" "$ENV_FILE"
                rm -f "${ENV_FILE}.bak"
            fi
        fi
        success "$ENV_FILE berhasil dibuat."
    else
        warn "$ENV_FILE sudah ada, melewati generate ulang."
    fi

    load_env

    if [[ ! -f "$NTFY_CFG" ]]; then
        if [[ ! -f "$NTFY_CFG_EXAMPLE" ]]; then
            error "Template $NTFY_CFG_EXAMPLE tidak ditemukan."
            exit 1
        fi
        info "Membuat $NTFY_CFG dari $NTFY_CFG_EXAMPLE..."
        cp "$NTFY_CFG_EXAMPLE" "$NTFY_CFG"
        sed -i.bak \
            -e "s|\${NTFY_BASE_URL}|${NTFY_BASE_URL:-http://127.0.0.1:8085}|g" \
            "$NTFY_CFG"
        rm -f "${NTFY_CFG}.bak"

        local fb_file="${NTFY_FIREBASE_KEY_FILE:-}"
        if [[ -z "$fb_file" || ! -f "engine/ntfy/$fb_file" ]]; then
            warn "File Firebase JSON tidak ditemukan di engine/ntfy/; menonaktifkan firebase-key-file di $NTFY_CFG."
            sed -i.bak 's|^firebase-key-file:|# firebase-key-file:|' "$NTFY_CFG"
            rm -f "${NTFY_CFG}.bak"
        fi
        success "$NTFY_CFG berhasil dibuat."
    else
        warn "$NTFY_CFG sudah ada, melewati generate ulang."
    fi
}

cmd_init_db() {
    check_prerequisites
    load_env
    check_core_network_and_image

    local net_name="${DOCKER_NETWORK:-$DEFAULT_NETWORK}"
    info "Memvalidasi konfigurasi DATABASES.NOTIFICATION dan menjalankan schema.sql..."

    docker run --rm \
        --network "$net_name" \
        -v "$CORE_YAML:/tmp/microservice.yaml:ro" \
        -v "$SCRIPT_DIR/schema.sql:/tmp/schema.sql:ro" \
        microservice-core:latest \
        python -c "
import sys, yaml, psycopg2

with open('/tmp/microservice.yaml', 'r', encoding='utf-8') as f:
    cfg = yaml.safe_load(f) or {}

db = cfg.get('DATABASES.NOTIFICATION')
if not db and isinstance(cfg.get('DATABASES'), dict):
    db = cfg['DATABASES'].get('NOTIFICATION')

if not isinstance(db, dict):
    sys.stderr.write('[ERROR] Konfigurasi DATABASES.NOTIFICATION tidak ditemukan di microservice.docker.yaml.\n')
    sys.stderr.write('[HINT] Tambahkan DATABASES.NOTIFICATION (HOST, NAME, USER, PASSWORD, PORT) lalu jalankan ulang.\n')
    sys.exit(1)

required = ['HOST', 'NAME', 'USER', 'PASSWORD']
missing = [k for k in required if not db.get(k)]
if missing:
    sys.stderr.write(f'[ERROR] Konfigurasi DATABASES.NOTIFICATION kurang lengkap. Field kosong/hilang: {missing}\n')
    sys.exit(1)

try:
    conn = psycopg2.connect(
        host=db['HOST'],
        port=int(db.get('PORT', 5432)),
        dbname=db['NAME'],
        user=db['USER'],
        password=db['PASSWORD'],
        connect_timeout=5,
    )
    conn.autocommit = True
    with open('/tmp/schema.sql', 'r', encoding='utf-8') as sf:
        sql = sf.read()
    with conn.cursor() as cur:
        cur.execute(sql)
    conn.close()
    print(f\"[OK] schema.sql berhasil dijalankan ke {db['HOST']}:{db.get('PORT', 5432)}/{db['NAME']}\")
except Exception as e:
    sys.stderr.write(f'[ERROR] Gagal koneksi atau eksekusi schema.sql ke DATABASES.NOTIFICATION: {e}\n')
    sys.exit(1)
"
}

cmd_install() {
    check_prerequisites
    init_configs
    check_core_network_and_image

    cmd_init_db

    info "Menarik image ntfy dan menyalakan service notification..."
    docker compose pull ntfy
    docker compose up -d

    echo ""
    success "Instalasi modul notification selesai!"
    cmd_status
    echo ""
    info "ntfy Server     : http://localhost:${NTFY_PORT:-8085} (internal: http://ntfy:8085)"
    info "Huey Worker     : queue 'notification' aktif"
}

cmd_up() {
    check_prerequisites
    load_env
    check_core_network_and_image
    docker compose up -d "$@"
    cmd_status
}

cmd_down() {
    check_prerequisites
    load_env
    docker compose down "$@"
}

cmd_restart() {
    check_prerequisites
    load_env
    check_core_network_and_image
    docker compose restart "$@"
}

cmd_logs() {
    check_prerequisites
    load_env
    docker compose logs -f --tail=100 "$@"
}

cmd_status() {
    check_prerequisites
    load_env
    echo ""
    docker compose ps
    echo ""
}

cmd_update() {
    check_prerequisites
    load_env
    check_core_network_and_image
    info "Update image ntfy dan restart modul notification..."
    docker compose pull ntfy
    docker compose up -d --remove-orphans
    success "Update selesai."
    cmd_status
}

cmd_help() {
    cat <<EOF
Notification Module Docker Manager

Penggunaan:
  ./docker.sh [command]

Tanpa argumen:
  ./docker.sh              Instalasi 1-klik (awal) atau start container ('up')

Commands:
  install                  Setup awal: cek core, generate .env & server.docker.yml, init-db, start
  init-db                  Validasi DATABASES.NOTIFICATION & jalankan notification/schema.sql
  up [service...]          Start container ntfy & worker-notification
  down                     Stop & hapus container modul notification
  restart [service...]     Restart semua atau service tertentu
  logs [service...]        Lihat log secara live
  status                   Tampilkan status container & healthcheck
  update                   Pull image ntfy terbaru & restart service
  help                     Tampilkan bantuan ini
EOF
}

main() {
    if [[ $# -eq 0 ]]; then
        if [[ ! -f "$ENV_FILE" || ! -f "$NTFY_CFG" ]]; then
            cmd_install
        else
            cmd_up
        fi
        return
    fi

    local cmd="$1"
    shift || true

    case "$cmd" in
        install)        cmd_install "$@" ;;
        init-db)        cmd_init_db ;;
        up)             cmd_up "$@" ;;
        down)           cmd_down "$@" ;;
        restart)        cmd_restart "$@" ;;
        logs)           cmd_logs "$@" ;;
        status)         cmd_status "$@" ;;
        update)         cmd_update "$@" ;;
        help|-h|--help) cmd_help ;;
        *)
            error "Command tidak dikenal: $cmd"
            cmd_help
            exit 1
            ;;
    esac
}

main "$@"
