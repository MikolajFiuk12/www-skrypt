#!/usr/bin/env bash
# ==========================================================
#   FIUK CYBER WEBSITE ENGINE v6.0
#   Bezpieczne zarządzanie witrynami Apache (HTTPS, własne porty)
# ==========================================================

set -uo pipefail
export LC_ALL="${LC_ALL:-C.UTF-8}"

VERSION="6.3"
DOMAIN="mikolajfiuk.pl"
DOMAIN_RE="${DOMAIN//./\\.}"
BASE="/var/www"
AVAILABLE="/etc/apache2/sites-available"
ENABLED="/etc/apache2/sites-enabled"
PORTS="/etc/apache2/ports.conf"
BACKUP="/var/backups/fiuk-cyber"
LOGDIR="/var/log/apache2"
CERT="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
KEY="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"
LOCKFILE="/var/lock/fiuk-cyber.lock"
TEMPLATE_FILE="/root/fiuk-index-template.html"
SITE_MARKER="# FIUK_CYBER_MANAGED=1"
PORT_RANGE_START=8443
PORT_RANGE_END=8543

# ---------- Kolory ----------
ORANGE=$'\033[38;5;208m'
AMBER=$'\033[38;5;214m'
WHITE=$'\033[1;37m'
RED=$'\033[1;31m'
GREEN=$'\033[1;32m'
YELLOW=$'\033[1;33m'
GRAY=$'\033[0;90m'
RESET=$'\033[0m'

# ---------- Start: root, zależności, blokada ----------
if [[ $EUID -ne 0 ]]; then
    echo "${RED}✘ Uruchom skrypt jako root (sudo).${RESET}"
    exit 1
fi

for CMD in apache2ctl a2ensite a2dissite a2enmod systemctl ss openssl flock; do
    if ! command -v "$CMD" >/dev/null 2>&1; then
        echo "${RED}✘ Brak wymaganego polecenia: $CMD${RESET}"
        exit 1
    fi
done

mkdir -p "$BACKUP"
chmod 700 "$BACKUP"

exec 9>"$LOCKFILE"
if ! flock -n 9; then
    echo "${RED}✘ Inna instancja skryptu już działa.${RESET}"
    exit 1
fi

trap 'echo; echo "${YELLOW}Przerwano.${RESET}"; exit 130' INT

# ==========================================================
#  INTERFEJS
# ==========================================================

ok()    { echo " ${GREEN}✔${RESET} $*"; }
fail()  { echo " ${RED}✘${RESET} $*"; }
warn()  { echo " ${YELLOW}!${RESET} $*"; }
info()  { echo " ${AMBER}›${RESET} $*"; }

hr() {
    local s="" i
    for ((i = 0; i < $1; i++)); do s+="─"; done
    echo "$s"
}

title() {
    echo " ${ORANGE}▌${RESET} ${WHITE}$1${RESET}"
    echo " ${ORANGE}$(hr 56)${RESET}"
    echo
}

pause() {
    echo
    read -rp " ${GRAY}Naciśnij ENTER, aby kontynuować...${RESET}" _
}

cert_days() {
    [[ -f "$CERT" ]] || { echo "?"; return; }
    local end now exp
    end="$(openssl x509 -enddate -noout -in "$CERT" 2>/dev/null | cut -d= -f2)"
    [[ -n "$end" ]] || { echo "?"; return; }
    exp="$(date -d "$end" +%s 2>/dev/null)" || { echo "?"; return; }
    now="$(date +%s)"
    echo $(( (exp - now) / 86400 ))
}

status_bar() {
    local apache sites days dcol acol
    if systemctl is-active --quiet apache2; then
        apache="działa"; acol="$GREEN"
    else
        apache="zatrzymany"; acol="$RED"
    fi
    sites="$(managed_confs | wc -l)/$(all_confs | wc -l)"
    days="$(cert_days)"
    if [[ "$days" == "?" ]]; then
        dcol="$RED"; days="brak certyfikatu"
    elif (( days < 15 )); then
        dcol="$RED"; days="${days} dni"
    elif (( days < 30 )); then
        dcol="$YELLOW"; days="${days} dni"
    else
        dcol="$GREEN"; days="${days} dni"
    fi
    echo " ${GRAY}Apache:${RESET} ${acol}${apache}${RESET}   ${GRAY}Strony (FIUK/razem):${RESET} ${WHITE}${sites}${RESET}   ${GRAY}SSL ważny:${RESET} ${dcol}${days}${RESET}"
    echo " ${GRAY}Domena:${RESET} ${WHITE}${DOMAIN}${RESET}   ${GRAY}Host:${RESET} ${WHITE}$(hostname)${RESET}"
    echo
}

header() {
    clear
    echo "${ORANGE}"
    printf '%s\n' \
        '  ███████╗██╗██╗   ██╗██╗  ██╗' \
        '  ██╔════╝██║██║   ██║██║ ██╔╝' \
        '  █████╗  ██║██║   ██║█████╔╝ ' \
        '  ██╔══╝  ██║██║   ██║██╔═██╗ ' \
        '  ██║     ██║╚██████╔╝██║  ██╗' \
        '  ╚═╝     ╚═╝ ╚═════╝ ╚═╝  ╚═╝'
    echo "${RESET}${WHITE}      C Y B E R   W E B S I T E   E N G I N E${RESET}  ${GRAY}v${VERSION}${RESET}"
    echo " ${ORANGE}$(hr 56)${RESET}"
    status_bar
}

# ==========================================================
#  FUNKCJE POMOCNICZE
# ==========================================================

timestamp() { date +%Y%m%d-%H%M%S; }

# Kolejny numer backupu (0001, 0002, ...) — nigdy się nie powtarza
next_backup_no() {
    local f="$BACKUP/.counter" n=0 d b
    [[ -f "$f" ]] && n="$(cat "$f" 2>/dev/null)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    n=$((10#$n))
    for d in "$BACKUP"/[0-9][0-9][0-9][0-9]-*; do
        [[ -d "$d" ]] || continue
        b="$(basename "$d")"; b="${b%%-*}"
        (( 10#$b > n )) && n=$((10#$b))
    done
    n=$((n + 1))
    echo "$n" > "$f"
    printf '%04d' "$n"
}

# Tworzy numerowany backup: ports.conf + sites-available + lista aktywnych stron
# Użycie: backup_config <akcja> [nazwa_strony]   (zwraca ścieżkę)
backup_config() {
    local action="${1:-manual}" site="${2:-}" no DEST
    no="$(next_backup_no)"
    DEST="$BACKUP/$no-$(timestamp)"
    mkdir -p "$DEST"
    cp -a "$PORTS" "$DEST/ports.conf"
    cp -a "$AVAILABLE" "$DEST/sites-available"
    ls -1 "$ENABLED" > "$DEST/enabled.list" 2>/dev/null
    {
        echo "number=$no"
        echo "date=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "action=$action"
        echo "site=$site"
    } > "$DEST/meta"
    echo "$DEST"
}

backup_no() { basename "$1" | cut -d- -f1; }

backup_label() {
    if [[ "$1" =~ ^[0-9]{4}- ]]; then echo "#${1%%-*}"; else echo "$1"; fi
}

backup_meta() { grep -m1 "^$2=" "$1/meta" 2>/dev/null | cut -d= -f2-; }

backup_by_number() {
    local nn d
    printf -v nn '%04d' "$((10#$1))"
    for d in "$BACKUP/$nn"-*; do
        [[ -d "$d" ]] && { echo "$d"; return 0; }
    done
    return 1
}

# Blok ograniczający dostęp do domeny (używany też przy tworzeniu strony)
domain_block() {
    cat <<BLOCK
    # FIUK_CYBER_DOMAIN_ONLY_BEGIN
    # Dostęp tylko przez domenę (blokada adresu IP i innych nazw hosta)
    <If "%{HTTP_HOST} !~ /^(www\.)?${DOMAIN_RE}(:[0-9]+)?\$/i">
        Require all denied
    </If>
    # FIUK_CYBER_DOMAIN_ONLY_END
BLOCK
}

valid_name() { [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,39}$ ]]; }

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 1024 <= 10#$1 && 10#$1 <= 65535 ))
}

port_in_ports_conf() {
    grep -Eq "^[[:space:]]*Listen[[:space:]]+([^[:space:]]+:)?$1([[:space:]]|$)" "$PORTS"
}

port_in_use() {
    ss -ltnH 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\\])$1$"
}

port_taken() { port_in_ports_conf "$1" || port_in_use "$1"; }

suggest_port() {
    local p
    for ((p = PORT_RANGE_START; p <= PORT_RANGE_END; p++)); do
        if ! port_taken "$p"; then echo "$p"; return; fi
    done
}

site_config() { echo "$AVAILABLE/fiuk-$1-$2.conf"; }
site_folder() { echo "$BASE/$1"; }

managed_confs() {
    local c
    for c in "$AVAILABLE"/fiuk-*.conf; do
        [[ -f "$c" ]] || continue
        grep -Fxq "$SITE_MARKER" "$c" || continue
        printf '%s\n' "$c"
    done
}

conf_id() { grep -m1 '^# FIUK_CYBER_ID=' "$1" | cut -d= -f2-; }

configtest_quiet() { apache2ctl configtest >/dev/null 2>&1; }

safe_folder() {
    # Zezwalaj na operacje rm/mv tylko wewnątrz $BASE
    [[ -n "$1" && "$1" == "$BASE"/?* && "$1" != *..* ]]
}

ufw_active() {
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

# ---------- Wszystkie strony Apache (także zewnętrzne) ----------

all_confs() {
    local c
    for c in "$AVAILABLE"/*.conf; do
        [[ -f "$c" ]] && printf '%s\n' "$c"
    done
}

is_managed() { grep -Fxq "$SITE_MARKER" "$1"; }

is_enabled() { [[ -e "$ENABLED/$(basename "$1")" ]]; }

conf_servername() { awk 'tolower($1)=="servername"{print $2; exit}' "$1"; }

conf_docroot() { awk 'tolower($1)=="documentroot"{print $2; exit}' "$1" | tr -d '"'; }

conf_ports() {
    local line a p out=""
    while IFS= read -r line; do
        line="${line#*<}"
        line="${line%%>*}"
        for a in $line; do
            [[ "${a,,}" == "virtualhost" ]] && continue
            if [[ "$a" == *:* ]]; then p="${a##*:}"; else p="80"; fi
            [[ "$p" =~ ^[0-9]+$ ]] && out+="$p,"
        done
    done < <(grep -iE '^[[:space:]]*<VirtualHost' "$1")
    out="${out%,}"
    echo "${out:-?}"
}

conf_logpath() { # plik dyrektywa
    local p
    p="$(awk -v k="$2" 'tolower($1)==tolower(k){print $2; exit}' "$1" | tr -d '"')"
    p="${p//\$\{APACHE_LOG_DIR\}/$LOGDIR}"
    p="${p//\$APACHE_LOG_DIR/$LOGDIR}"
    if [[ -z "$p" || "$p" == \|* || "$p" == syslog* ]]; then return 0; fi
    [[ "$p" == /* ]] || p="/etc/apache2/$p"
    echo "$p"
}

status_label() {
    if is_enabled "$1"; then
        echo "${GREEN}● aktywna${RESET}"
    else
        echo "${RED}○ wyłączona${RESET}"
    fi
}

# Wybór strony z numerowanej listy -> SEL_CONF, SEL_NAME, SEL_PORT, SEL_MANAGED
# $1 = "managed" (tylko FIUK CYBER) albo "all" (wszystkie strony Apache)
pick_site() {
    local mode="${1:-managed}"
    local -a confs=()
    local c i=1 n id label tag ports

    if [[ "$mode" == "all" ]]; then
        mapfile -t confs < <(all_confs)
    else
        mapfile -t confs < <(managed_confs)
    fi

    if (( ${#confs[@]} == 0 )); then
        warn "Brak witryn do wyboru."
        return 1
    fi

    for c in "${confs[@]}"; do
        if is_managed "$c"; then
            id="$(conf_id "$c")"
            label="${id%%:*}"
            ports="${id##*:}"
            tag="${ORANGE}[FIUK]${RESET}"
        else
            label="$(basename "$c" .conf)"
            ports="$(conf_ports "$c")"
            tag="${GRAY}[zewn.]${RESET}"
        fi
        echo " ${WHITE}[$i]${RESET} ${WHITE}${label}${RESET} $tag ${GRAY}port${RESET} ${ports}  $(status_label "$c")"
        ((i++))
    done
    echo " ${WHITE}[0]${RESET} Anuluj"
    echo

    read -rp " Wybierz numer: " n
    if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#confs[@]} )); then
        info "Anulowano."
        return 1
    fi

    SEL_CONF="${confs[n-1]}"
    if is_managed "$SEL_CONF"; then
        id="$(conf_id "$SEL_CONF")"
        SEL_NAME="${id%%:*}"
        SEL_PORT="${id##*:}"
        SEL_MANAGED=1
        valid_name "$SEL_NAME" && valid_port "$SEL_PORT" || return 1
    else
        SEL_NAME="$(basename "$SEL_CONF" .conf)"
        SEL_PORT="$(conf_ports "$SEL_CONF")"
        SEL_MANAGED=0
    fi
    return 0
}

# ==========================================================
#  TWORZENIE STRONY
# ==========================================================

rollback_create() { # DEST CONF FOLDER
    cp -a "$1/ports.conf" "$PORTS"
    a2dissite "$(basename "$2")" >/dev/null 2>&1
    rm -f -- "$2" "$ENABLED/$(basename "$2")"
    safe_folder "$3" && rm -rf -- "$3"
}

create_site() {
    header
    title "NOWA STRONA WWW"

    local NAME PORT SUG FOLDER CONF DEST
    read -rp " Nazwa folderu: " NAME
    if ! valid_name "$NAME"; then
        fail "Nieprawidłowa nazwa (litery, cyfry, _ i -, max 40 znaków)."
        pause; return
    fi

    SUG="$(suggest_port)"
    if [[ -n "$SUG" ]]; then
        read -rp " Port HTTPS [${SUG}]: " PORT
        PORT="${PORT:-$SUG}"
    else
        read -rp " Port HTTPS: " PORT
    fi

    if ! valid_port "$PORT"; then
        fail "Nieprawidłowy port (dozwolone 1024–65535)."
        pause; return
    fi
    PORT=$((10#$PORT))

    FOLDER="$(site_folder "$NAME")"
    CONF="$(site_config "$NAME" "$PORT")"
    local PORT_MARKER="# FIUK_CYBER_PORT_${NAME}_${PORT}"
    local ID_MARKER="# FIUK_CYBER_ID=${NAME}:${PORT}"

    echo
    title "SPRAWDZANIE WARUNKÓW"

    if [[ -e "$FOLDER" ]]; then
        fail "Folder $FOLDER już istnieje. Nie nadpisuję."; pause; return
    fi
    ok "Folder jest wolny"

    if [[ -e "$CONF" || -e "$ENABLED/$(basename "$CONF")" ]]; then
        fail "Konfiguracja już istnieje."; pause; return
    fi
    ok "Konfiguracja jest wolna"

    if port_taken "$PORT"; then
        fail "Port $PORT jest zajęty lub już skonfigurowany."; pause; return
    fi
    ok "Port $PORT jest wolny"

    if [[ ! -f "$CERT" || ! -f "$KEY" ]]; then
        fail "Nie znaleziono certyfikatu SSL ($CERT)."; pause; return
    fi
    ok "Certyfikat SSL znaleziony"

    if ! configtest_quiet; then
        fail "Obecna konfiguracja Apache jest uszkodzona. Napraw ją najpierw."
        apache2ctl configtest
        pause; return
    fi
    ok "Obecna konfiguracja Apache jest poprawna"

    echo
    title "TWORZENIE"

    DEST="$(backup_config create "$NAME")"
    ok "Backup ${WHITE}#$(backup_no "$DEST")${RESET} zapisany: $DEST"

    if ! a2enmod ssl >/dev/null 2>&1; then
        fail "Nie udało się włączyć mod_ssl."; pause; return
    fi
    ok "mod_ssl aktywny"

    mkdir -p "$FOLDER"
    printf 'FIUK_CYBER|%s|%s\n' "$NAME" "$PORT" > "$FOLDER/.fiuk-cyber-managed"

    render_index "$FOLDER/index.html" "$FOLDER"

    chown -R www-data:www-data "$FOLDER"
    chmod 755 "$FOLDER"
    chmod 644 "$FOLDER/index.html" "$FOLDER/.fiuk-cyber-managed"
    ok "Folder i strona startowa utworzone"

    {
        echo "$PORT_MARKER"
        echo "Listen $PORT"
    } >> "$PORTS"

    cat > "$CONF" <<APACHE
$SITE_MARKER
$ID_MARKER
<VirtualHost *:$PORT>
    ServerName $DOMAIN
    DocumentRoot $FOLDER

    <Directory $FOLDER>
        Options -Indexes +FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    # Ukryj pliki zaczynające się od kropki (np. znacznik zarządzania)
    <FilesMatch "^\.">
        Require all denied
    </FilesMatch>

$(domain_block)

    SSLEngine on
    SSLProtocol all -SSLv3 -TLSv1 -TLSv1.1
    SSLCertificateFile $CERT
    SSLCertificateKeyFile $KEY

    <IfModule mod_headers.c>
        Header always set X-Content-Type-Options "nosniff"
        Header always set X-Frame-Options "SAMEORIGIN"
        Header always set Referrer-Policy "strict-origin-when-cross-origin"
        Header always set Strict-Transport-Security "max-age=31536000"
    </IfModule>

    ErrorLog \${APACHE_LOG_DIR}/fiuk-$NAME-error.log
    CustomLog \${APACHE_LOG_DIR}/fiuk-$NAME-access.log combined
</VirtualHost>
APACHE
    ok "Konfiguracja VirtualHost zapisana"

    if ! a2ensite "$(basename "$CONF")" >/dev/null 2>&1; then
        fail "Nie udało się aktywować witryny. Przywracam stan."
        rollback_create "$DEST" "$CONF" "$FOLDER"
        pause; return
    fi
    ok "Witryna aktywowana"

    if ! configtest_quiet; then
        fail "Błąd konfiguracji. Przywracam poprzedni stan."
        rollback_create "$DEST" "$CONF" "$FOLDER"
        apache2ctl configtest
        pause; return
    fi
    ok "Test konfiguracji przeszedł"

    if ! systemctl reload apache2; then
        fail "Reload nie powiódł się. Przywracam konfigurację."
        rollback_create "$DEST" "$CONF" "$FOLDER"
        configtest_quiet && systemctl reload apache2
        pause; return
    fi
    ok "Apache przeładowany"

    if ufw_active; then
        local ANS
        read -rp " UFW jest aktywny. Otworzyć port $PORT/tcp? (T/n): " ANS
        if [[ ! "$ANS" =~ ^[nN] ]]; then
            ufw allow "$PORT/tcp" >/dev/null 2>&1 && ok "Port $PORT/tcp otwarty w UFW" || warn "Nie udało się dodać reguły UFW"
        fi
    fi

    echo
    echo " ${GREEN}★ STRONA ZOSTAŁA UTWORZONA!${RESET}"
    echo "   Folder: $FOLDER"
    echo "   Port:   $PORT"
    echo "   Adres:  ${WHITE}https://$DOMAIN:$PORT/${RESET}"
    echo "   Backup: ${WHITE}#$(backup_no "$DEST")${RESET} ($DEST)"
    pause
}

# ==========================================================
#  LISTA WSZYSTKICH STRON
# ==========================================================

list_sites() {
    header
    title "WSZYSTKIE STRONY APACHE"

    local c bn id NAME PORT root sn size found=0
    while IFS= read -r c; do
        [[ -n "$c" ]] || continue
        bn="$(basename "$c")"
        sn="$(conf_servername "$c")"
        root="$(conf_docroot "$c")"

        if is_managed "$c"; then
            id="$(conf_id "$c")"
            NAME="${id%%:*}"; PORT="${id##*:}"
            size="$(du -sh "$(site_folder "$NAME")" 2>/dev/null | cut -f1)"
            echo " ${ORANGE}${NAME}${RESET} ${ORANGE}[FIUK CYBER]${RESET}  $(status_label "$c")"
            echo "   ${GRAY}Port:${RESET}   $PORT"
            echo "   ${GRAY}Folder:${RESET} $(site_folder "$NAME") ${GRAY}(${size:-?})${RESET}"
            echo "   ${GRAY}Adres:${RESET}  https://$DOMAIN:$PORT/"
            if grep -Fq "FIUK_CYBER_DOMAIN_ONLY_BEGIN" "$c"; then
                echo "   ${GRAY}Tylko domena:${RESET} ${GREEN}TAK${RESET}"
            else
                echo "   ${GRAY}Tylko domena:${RESET} ${YELLOW}NIE${RESET} ${GRAY}(opcja 5)${RESET}"
            fi
        else
            echo " ${WHITE}${bn%.conf}${RESET} ${GRAY}[zewnętrzna]${RESET}  $(status_label "$c")"
            echo "   ${GRAY}Plik:${RESET}       $c"
            echo "   ${GRAY}Porty:${RESET}      $(conf_ports "$c")"
            echo "   ${GRAY}ServerName:${RESET} ${sn:-—}"
            echo "   ${GRAY}Katalog:${RESET}    ${root:-—}"
        fi
        echo
        found=1
    done < <(all_confs)

    (( found )) || warn "Nie znaleziono żadnych witryn w $AVAILABLE."
    pause
}

view_site() {
    header
    title "PODGLĄD KONFIGURACJI"

    pick_site all || { pause; return; }

    echo
    echo " ${ORANGE}── $SEL_CONF ──${RESET}"
    cat -n "$SEL_CONF" | sed 's/^/ /'
    pause
}

# ==========================================================
#  WŁĄCZANIE / WYŁĄCZANIE (wszystkie strony)
# ==========================================================

toggle_site() {
    header
    title "WŁĄCZ / WYŁĄCZ STRONĘ"

    pick_site all || { pause; return; }

    local BN ANS
    BN="$(basename "$SEL_CONF")"
    echo

    if (( SEL_MANAGED == 0 )); then
        warn "To strona zewnętrzna (nie utworzona przez FIUK CYBER)."
        read -rp " Na pewno zmienić jej stan? (T/n): " ANS
        if [[ "$ANS" =~ ^[nN] ]]; then
            info "Anulowano."; pause; return
        fi
    fi

    if is_enabled "$SEL_CONF"; then
        if a2dissite "$BN" >/dev/null 2>&1; then
            ok "Witryna $SEL_NAME wyłączona"
        else
            fail "Nie udało się wyłączyć."; pause; return
        fi
    else
        if a2ensite "$BN" >/dev/null 2>&1; then
            ok "Witryna $SEL_NAME włączona"
        else
            fail "Nie udało się włączyć."; pause; return
        fi
    fi

    if configtest_quiet && systemctl reload apache2; then
        ok "Apache przeładowany"
    else
        fail "Błąd konfiguracji — cofam zmianę."
        if is_enabled "$SEL_CONF"; then a2dissite "$BN" >/dev/null 2>&1; else a2ensite "$BN" >/dev/null 2>&1; fi
        apache2ctl configtest
    fi
    pause
}

# ==========================================================
#  USUWANIE STRONY
# ==========================================================

delete_site() {
    header
    title "BEZPIECZNE USUWANIE STRONY"
    info "Usuwać można tylko strony FIUK CYBER (zewnętrzne można wyłączyć)."
    echo

    pick_site managed || { pause; return; }

    local NAME="$SEL_NAME" PORT="$SEL_PORT"
    local FOLDER CONF BN LINK PORT_MARKER ID_MARKER MARKER_COUNT MARKER_LINE NEXT_LINE CONFIRM DEST DELETED_FOLDER

    FOLDER="$(site_folder "$NAME")"
    CONF="$(site_config "$NAME" "$PORT")"
    BN="$(basename "$CONF")"
    LINK="$ENABLED/$BN"
    PORT_MARKER="# FIUK_CYBER_PORT_${NAME}_${PORT}"
    ID_MARKER="# FIUK_CYBER_ID=${NAME}:${PORT}"

    echo
    if [[ ! -f "$CONF" ]] ||
       ! grep -Fxq "$SITE_MARKER" "$CONF" ||
       ! grep -Fxq "$ID_MARKER" "$CONF" ||
       ! grep -Fq "<VirtualHost *:$PORT>" "$CONF"; then
        fail "Odmowa usunięcia: konfiguracja nie ma poprawnych znaczników FIUK CYBER."
        pause; return
    fi

    if [[ ! -f "$FOLDER/.fiuk-cyber-managed" ]] ||
       ! grep -Fxq "FIUK_CYBER|$NAME|$PORT" "$FOLDER/.fiuk-cyber-managed"; then
        fail "Nieprawidłowy znacznik folderu. Nic nie usuwam."
        pause; return
    fi

    if ! safe_folder "$FOLDER"; then
        fail "Folder poza dozwolonym katalogiem. Nic nie usuwam."
        pause; return
    fi

    MARKER_COUNT="$(grep -Fxc -- "$PORT_MARKER" "$PORTS" || true)"
    if [[ "$MARKER_COUNT" != "1" ]]; then
        fail "Nie znaleziono dokładnie jednego znacznika portu w ports.conf."
        info "Port pozostaje nietknięty — wymagana ręczna kontrola."
        pause; return
    fi

    MARKER_LINE="$(grep -Fnx -- "$PORT_MARKER" "$PORTS" | cut -d: -f1)"
    NEXT_LINE="$(sed -n "$((MARKER_LINE + 1))p" "$PORTS")"
    if [[ "$NEXT_LINE" != "Listen $PORT" ]]; then
        fail "Znacznik portu nie jest powiązany z oczekiwanym wpisem Listen."
        pause; return
    fi

    echo " ${WHITE}Witryna:${RESET} $NAME"
    echo " ${WHITE}Port:${RESET}    $PORT"
    echo " ${WHITE}Folder:${RESET}  $FOLDER"
    echo
    info "Folder zostanie przeniesiony do kopii bezpieczeństwa (nie kasuję go)."
    read -rp " Czy na pewno usunąć witrynę? (TAK/NIE): " CONFIRM
    if [[ "${CONFIRM^^}" != "TAK" ]]; then
        info "Anulowano."; pause; return
    fi

    echo
    DEST="$(backup_config delete "$NAME")"
    mkdir -p "$DEST/deleted"
    DELETED_FOLDER="$DEST/deleted/$NAME-$PORT"

    cp -a "$CONF" "$DEST/site.conf"
    [[ -L "$LINK" ]] && cp -a "$LINK" "$DEST/site-enabled-link"
    ok "Backup ${WHITE}#$(backup_no "$DEST")${RESET} zapisany: $DEST"

    if ! mv -- "$FOLDER" "$DELETED_FOLDER"; then
        fail "Nie udało się zabezpieczyć folderu."; pause; return
    fi
    ok "Folder przeniesiony do kopii"

    a2dissite "$BN" >/dev/null 2>&1
    rm -f -- "$LINK" "$CONF"
    sed -i "${MARKER_LINE},$((MARKER_LINE + 1))d" "$PORTS"

    restore_state() {
        cp -a "$DEST/ports.conf" "$PORTS"
        cp -a "$DEST/site.conf" "$CONF"
        [[ -L "$DEST/site-enabled-link" ]] && cp -a "$DEST/site-enabled-link" "$LINK"
        mv -- "$DELETED_FOLDER" "$FOLDER"
    }

    if ! configtest_quiet; then
        fail "Błąd Apache. Przywracam poprzedni stan."
        restore_state
        apache2ctl configtest
        pause; return
    fi
    ok "Test konfiguracji przeszedł"

    if ! systemctl reload apache2; then
        fail "Reload nie powiódł się. Przywracam poprzedni stan."
        restore_state
        configtest_quiet && systemctl reload apache2
        pause; return
    fi
    ok "Apache przeładowany"

    if ufw_active && ufw status 2>/dev/null | grep -Eq "^$PORT/tcp"; then
        ufw delete allow "$PORT/tcp" >/dev/null 2>&1 && ok "Reguła UFW dla $PORT/tcp usunięta"
    fi

    echo
    echo " ${GREEN}★ WITRYNA ZOSTAŁA USUNIĘTA${RESET}"
    echo "   Folder zabezpieczony: $DELETED_FOLDER"
    echo "   Backup:               #$(backup_no "$DEST")  ($DEST)"
    echo "   ${GRAY}(można ją przywrócić opcją z menu)${RESET}"
    pause
}

# ==========================================================
#  PRZYWRACANIE USUNIĘTEJ STRONY
# ==========================================================

restore_site() {
    header
    title "PRZYWRACANIE USUNIĘTEJ STRONY"

    local -a items=()
    local d base bk i=1 n

    for d in "$BACKUP"/*/deleted/*; do
        [[ -d "$d" ]] && items+=("$d")
    done

    if (( ${#items[@]} == 0 )); then
        warn "Brak usuniętych stron w kopiach zapasowych."
        pause; return
    fi

    for d in "${items[@]}"; do
        base="$(basename "$d")"
        bk="$(basename "$(dirname "$(dirname "$d")")")"
        echo " ${WHITE}[$i]${RESET} ${ORANGE}${base%-*}${RESET}  ${GRAY}port${RESET} ${base##*-}  ${GRAY}backup $(backup_label "$bk")${RESET}"
        ((i++))
    done
    echo " ${WHITE}[0]${RESET} Anuluj"
    echo

    read -rp " Wybierz numer: " n
    if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#items[@]} )); then
        info "Anulowano."; pause; return
    fi

    d="${items[n-1]}"
    base="$(basename "$d")"
    local NAME="${base%-*}" PORT="${base##*-}"
    local BKDIR FOLDER CONF BN DEST
    BKDIR="$(dirname "$(dirname "$d")")"
    FOLDER="$(site_folder "$NAME")"
    CONF="$(site_config "$NAME" "$PORT")"
    BN="$(basename "$CONF")"

    echo
    if ! valid_name "$NAME" || ! valid_port "$PORT"; then
        fail "Nieprawidłowa nazwa lub port w kopii."; pause; return
    fi
    if [[ ! -f "$BKDIR/site.conf" ]] || ! grep -Fxq "# FIUK_CYBER_ID=${NAME}:${PORT}" "$BKDIR/site.conf"; then
        fail "Kopia konfiguracji jest niekompletna lub nie pasuje."; pause; return
    fi
    if [[ -e "$FOLDER" || -e "$CONF" ]]; then
        fail "Folder lub konfiguracja o tej nazwie już istnieje."; pause; return
    fi
    if port_taken "$PORT"; then
        fail "Port $PORT jest teraz zajęty."; pause; return
    fi
    safe_folder "$FOLDER" || { fail "Niedozwolona ścieżka."; pause; return; }

    DEST="$(backup_config restore-site "$NAME")"
    mv -- "$d" "$FOLDER" || { fail "Nie udało się przenieść folderu."; pause; return; }
    cp -a "$BKDIR/site.conf" "$CONF"
    {
        echo "# FIUK_CYBER_PORT_${NAME}_${PORT}"
        echo "Listen $PORT"
    } >> "$PORTS"
    [[ -L "$BKDIR/site-enabled-link" ]] && a2ensite "$BN" >/dev/null 2>&1

    undo() {
        cp -a "$DEST/ports.conf" "$PORTS"
        a2dissite "$BN" >/dev/null 2>&1
        rm -f -- "$CONF" "$ENABLED/$BN"
        mv -- "$FOLDER" "$d"
    }

    if ! configtest_quiet; then
        fail "Błąd konfiguracji. Cofam."
        undo; apache2ctl configtest; pause; return
    fi
    if ! systemctl reload apache2; then
        fail "Reload nie powiódł się. Cofam."
        undo; configtest_quiet && systemctl reload apache2; pause; return
    fi

    echo " ${GREEN}★ WITRYNA PRZYWRÓCONA!${RESET}  ${GRAY}(backup przed zmianą: #$(backup_no "$DEST"))${RESET}"
    echo "   Adres: ${WHITE}https://$DOMAIN:$PORT/${RESET}"
    pause
}

# ==========================================================
#  LOGI (wszystkie strony)
# ==========================================================

show_logs() {
    header
    title "LOGI WITRYNY"

    pick_site all || { pause; return; }

    local EL AL
    if (( SEL_MANAGED )); then
        EL="$LOGDIR/fiuk-$SEL_NAME-error.log"
        AL="$LOGDIR/fiuk-$SEL_NAME-access.log"
    else
        EL="$(conf_logpath "$SEL_CONF" ErrorLog)"
        AL="$(conf_logpath "$SEL_CONF" CustomLog)"
        [[ -n "$EL" ]] || EL="$LOGDIR/error.log"
        [[ -n "$AL" ]] || AL="$LOGDIR/access.log"
    fi

    echo
    echo " ${ORANGE}── Błędy (ostatnie 20): $EL ──${RESET}"
    if [[ -f "$EL" ]]; then tail -n 20 "$EL"; else info "Brak pliku."; fi
    echo
    echo " ${ORANGE}── Dostęp (ostatnie 20): $AL ──${RESET}"
    if [[ -f "$AL" ]]; then tail -n 20 "$AL"; else info "Brak pliku."; fi
    pause
}

# ==========================================================
#  DOSTĘP TYLKO PRZEZ DOMENĘ
# ==========================================================

lock_domain() {
    header
    title "DOSTĘP TYLKO PRZEZ DOMENĘ"
    info "Włącza/wyłącza blokadę wejścia przez adres IP (odpowiedź 403)."
    echo

    pick_site managed || { pause; return; }

    local BKP TMP MSG BN
    BN="$(basename "$SEL_CONF")"
    echo
    BKP="$(backup_config domain-lock "$SEL_NAME")"
    ok "Backup ${WHITE}#$(backup_no "$BKP")${RESET} zapisany"

    if grep -Fq "FIUK_CYBER_DOMAIN_ONLY_BEGIN" "$SEL_CONF"; then
        sed -i '/FIUK_CYBER_DOMAIN_ONLY_BEGIN/,/FIUK_CYBER_DOMAIN_ONLY_END/d' "$SEL_CONF"
        MSG="wyłączona (strona dostępna też przez IP)"
    else
        TMP="$(mktemp)"
        domain_block > "$TMP"
        sed -i "/^[[:space:]]*SSLEngine on/r $TMP" "$SEL_CONF"
        rm -f -- "$TMP"
        MSG="włączona (tylko https://$DOMAIN:$SEL_PORT/)"
        if ! grep -Fq "FIUK_CYBER_DOMAIN_ONLY_BEGIN" "$SEL_CONF"; then
            fail "Nie znaleziono linii SSLEngine — cofam."
            cp -a "$BKP/sites-available/$BN" "$SEL_CONF"
            pause; return
        fi
    fi

    if configtest_quiet && systemctl reload apache2; then
        ok "Blokada $MSG"
    else
        fail "Błąd konfiguracji — przywracam z backupu #$(backup_no "$BKP")."
        cp -a "$BKP/sites-available/$BN" "$SEL_CONF"
        apache2ctl configtest
        configtest_quiet && systemctl reload apache2
    fi
    pause
}

# ==========================================================
#  BACKUPY
# ==========================================================

list_backups() {
    header
    title "BACKUPY"

    local d n found=0 num size extra
    for d in "$BACKUP"/*/; do
        d="${d%/}"
        [[ -d "$d" ]] || continue
        n="$(basename "$d")"
        size="$(du -sh "$d" 2>/dev/null | cut -f1)"
        extra=""
        [[ -d "$d/deleted" ]] && extra+=" ${YELLOW}[folder usuniętej strony]${RESET}"
        [[ -f "$d/site-files.tar.gz" ]] && extra+=" ${YELLOW}[zawartość strony .tar.gz]${RESET}"
        if [[ "$n" =~ ^[0-9]{4}- ]]; then
            num="#${n%%-*}"
            echo " ${ORANGE}${num}${RESET}  ${GRAY}$(backup_meta "$d" date)${RESET}  ${WHITE}$(backup_meta "$d" action)${RESET}  $(backup_meta "$d" site)  ${GRAY}(${size})${RESET}$extra"
        else
            echo " ${GRAY}stary${RESET}  ${GRAY}${n}${RESET}  ${GRAY}(${size})${RESET}$extra"
        fi
        found=1
    done

    (( found )) || warn "Brak backupów."
    echo
    info "Ścieżka: $BACKUP"
    pause
}

# Zastosuj konfigurację z katalogu backupu (ports.conf + sites-available + aktywne strony)
apply_backup() {
    local BK="$1" f
    cp -a "$BK/ports.conf" "$PORTS"
    cp -a "$BK/sites-available/." "$AVAILABLE/"

    while IFS= read -r f; do
        [[ "$f" == *.conf && -f "$AVAILABLE/$f" ]] || continue
        [[ -e "$ENABLED/$f" ]] || a2ensite "$f" >/dev/null 2>&1
    done < "$BK/enabled.list"

    for f in "$ENABLED"/*.conf; do
        [[ -L "$f" ]] || continue
        f="$(basename "$f")"
        grep -Fxq "$f" "$BK/enabled.list" || a2dissite "$f" >/dev/null 2>&1
    done
}

restore_config() {
    header
    title "PRZYWRACANIE KONFIGURACJI Z BACKUPU"
    warn "Przywraca ports.conf, konfiguracje stron i listę aktywnych stron."
    warn "Strony utworzone PO tym backupie zostaną wyłączone (pliki zostają)."
    warn "Zawartość folderów w $BASE nie jest zmieniana."
    echo

    local N BK PRE CONFIRM
    read -rp " Numer backupu (np. 7): " N
    if ! [[ "$N" =~ ^[0-9]{1,6}$ ]]; then
        fail "Podaj sam numer."; pause; return
    fi

    BK="$(backup_by_number "$N")" || { fail "Nie ma backupu o numerze $N."; pause; return; }
    if [[ ! -f "$BK/ports.conf" || ! -d "$BK/sites-available" || ! -f "$BK/enabled.list" ]]; then
        fail "Backup nie zawiera pełnej konfiguracji."; pause; return
    fi

    echo
    echo " ${WHITE}Backup #$(backup_no "$BK")${RESET}: $(backup_meta "$BK" date) — $(backup_meta "$BK" action) $(backup_meta "$BK" site)"
    read -rp " Przywrócić tę konfigurację? (TAK/NIE): " CONFIRM
    [[ "${CONFIRM^^}" == "TAK" ]] || { info "Anulowano."; pause; return; }

    PRE="$(backup_config before-restore "#$(backup_no "$BK")")"
    ok "Backup bieżącego stanu: ${WHITE}#$(backup_no "$PRE")${RESET}"

    apply_backup "$BK"

    if ! configtest_quiet; then
        fail "Błąd konfiguracji — wracam do stanu sprzed przywrócenia (#$(backup_no "$PRE"))."
        apply_backup "$PRE"
        apache2ctl configtest
        pause; return
    fi
    if ! systemctl reload apache2; then
        fail "Reload nie powiódł się — wracam do stanu sprzed przywrócenia."
        apply_backup "$PRE"
        configtest_quiet && systemctl reload apache2
        pause; return
    fi

    ok "Konfiguracja z backupu #$(backup_no "$BK") przywrócona"
    pause
}

backup_site_files() {
    header
    title "BACKUP ZAWARTOŚCI STRONY (.tar.gz)"

    pick_site all || { pause; return; }

    local ROOT DEST
    if (( SEL_MANAGED )); then
        ROOT="$(site_folder "$SEL_NAME")"
    else
        ROOT="$(conf_docroot "$SEL_CONF")"
    fi
    ROOT="${ROOT%/}"

    echo
    if [[ -z "$ROOT" || "$ROOT" != /*/* || ! -d "$ROOT" ]]; then
        fail "Nie można ustalić bezpiecznego katalogu strony (${ROOT:-brak})."
        pause; return
    fi

    DEST="$(backup_config site-files "$SEL_NAME")"
    if tar -czf "$DEST/site-files.tar.gz" -C "$(dirname "$ROOT")" "$(basename "$ROOT")"; then
        ok "Backup ${WHITE}#$(backup_no "$DEST")${RESET}: $DEST/site-files.tar.gz ($(du -sh "$DEST/site-files.tar.gz" | cut -f1))"
        info "Rozpakowanie: tar -xzf $DEST/site-files.tar.gz -C $(dirname "$ROOT")"
    else
        fail "Nie udało się utworzyć archiwum."
        rm -rf -- "$DEST"
    fi
    pause
}

backups_menu() {
    local O
    while true; do
        header
        title "BACKUPY"
        echo " ${WHITE}[1]${RESET} Lista backupów (numerowane)"
        echo " ${WHITE}[2]${RESET} Przywróć konfigurację z backupu (po numerze)"
        echo " ${WHITE}[3]${RESET} Przywróć usuniętą stronę"
        echo " ${WHITE}[4]${RESET} Backup zawartości strony (.tar.gz)"
        echo " ${WHITE}[0]${RESET} Powrót"
        echo
        read -rp " ${ORANGE}›${RESET} Wybierz opcję: " O
        case "$O" in
            1) list_backups ;;
            2) restore_config ;;
            3) restore_site ;;
            4) backup_site_files ;;
            0) return ;;
            *) warn "Nieznana opcja."; sleep 1 ;;
        esac
    done
}

# ==========================================================
#  DIAGNOSTYKA
# ==========================================================

diagnostics() {
    header
    title "DIAGNOSTYKA APACHE"

    echo " ${ORANGE}── Test konfiguracji ──${RESET}"
    apache2ctl configtest
    echo

    echo " ${ORANGE}── Certyfikat SSL ──${RESET}"
    if [[ -f "$CERT" ]]; then
        openssl x509 -in "$CERT" -noout -subject -issuer -enddate 2>/dev/null | sed 's/^/ /'
        echo " Pozostało dni: $(cert_days)"
    else
        fail "Brak certyfikatu: $CERT"
    fi
    echo

    echo " ${ORANGE}── Porty Listen (ports.conf) ──${RESET}"
    grep -n 'FIUK_CYBER_PORT\|^[[:space:]]*Listen' "$PORTS" | sed 's/^/ /'
    echo

    echo " ${ORANGE}── Nasłuch (ss) ──${RESET}"
    ss -ltnp | sed 's/^/ /'
    echo

    echo " ${ORANGE}── Witryny FIUK CYBER ──${RESET}"
    managed_confs | sed 's/^/ /'
    echo

    echo " ${ORANGE}── Virtual hosts ──${RESET}"
    apache2ctl -S 2>&1 | sed 's/^/ /'
    echo

    echo " ${ORANGE}── Miejsce na dysku ──${RESET}"
    df -h "$BASE" | sed 's/^/ /'
    pause
}

# ==========================================================
#  MENU
# ==========================================================

# ==========================================================
#  SZABLON STRONY STARTOWEJ (index.html)
# ==========================================================
# Wbudowany szablon strony. Znaczniki: @@DOMAIN@@ @@FOLDER@@ @@DATE@@
# Możesz go edytować wprost poniżej (między znacznikami FIUK_TEMPLATE).
# Własny szablon w osobnym pliku: ./fiuk-cyber.sh --export-template
# -> edytuj $TEMPLATE_FILE; jeśli istnieje, jest używany zamiast wbudowanego.

template_html() {
    cat <<'FIUK_TEMPLATE'
<!doctype html>
<html lang="pl">
<head>
<meta charset="utf-8">
<script>
/* Dostęp tylko przez domenę: wejście przez IP lub inną nazwę hosta
   jest przekierowywane na domenę. */
(function () {
    var ALLOWED = ['@@DOMAIN@@', 'www.@@DOMAIN@@'];
    var TARGET  = '@@DOMAIN@@';
    if (location.protocol === 'file:') return;
    if (ALLOWED.indexOf(location.hostname.toLowerCase()) === -1) {
        document.documentElement.style.display = 'none';
        var port = (location.protocol === 'https:' && location.port) ? ':' + location.port : '';
        location.replace('https://' + TARGET + port + location.pathname + location.search + location.hash);
    }
})();
</script>
<meta name="robots" content="noindex">
<meta name="theme-color" content="#060913">
<meta http-equiv="x-ua-compatible" content="ie=edge">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Cache-Control" content="no-cache, no-store, must-revalidate">
<meta http-equiv="Pragma" content="no-cache">
<meta http-equiv="Expires" content="0">
<title>@@DOMAIN@@</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 88 102'%3E%3Cpolygon fill='%230682B4' points='88,52 38,3 24,17 59,52 24,88 38,102'/%3E%3Cpolygon fill='%2331B7E9' points='85,49 35,0 21,14 56,49 21,85 35,99'/%3E%3C/svg%3E">
<link href="https://fonts.googleapis.com/css2?family=Open+Sans:wght@400;600;800&display=swap" rel="stylesheet">
<style>
:root{color-scheme:dark;--ink:#e9efff;--purple:#9a89e8;--gold:#ffcd6c;--blue:#31b7e9;--blue2:#0682b4}
*{box-sizing:border-box;margin:0}
html,body{min-height:100%}
body{font-family:'Open Sans',system-ui,sans-serif;color:var(--ink);background:#060913;overflow-x:hidden;
    display:flex;align-items:center;justify-content:center;padding:4vh 4vw;min-height:100vh}

/* tło: płynące plamy światła */
.blob{position:fixed;border-radius:50%;filter:blur(70px);opacity:.32;z-index:0;pointer-events:none}
.b1{width:46vmax;height:46vmax;background:#0b5d85;left:-12vmax;top:-14vmax;animation:drift 18s ease-in-out infinite alternate}
.b2{width:38vmax;height:38vmax;background:#7a5410;right:-10vmax;bottom:-12vmax;animation:drift 22s ease-in-out infinite alternate-reverse}
.b3{width:28vmax;height:28vmax;background:#3b2a7a;left:45%;top:30%;animation:drift 26s ease-in-out infinite alternate}
@keyframes drift{to{transform:translate(8vmax,6vmax) scale(1.15)}}

.card{position:relative;z-index:1;width:min(960px,100%);background:rgba(14,19,38,.78);
    backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);border:1px solid rgba(140,170,255,.14);
    border-radius:22px;padding:clamp(1.6rem,4vw,3.4rem);text-align:center;overflow:hidden;
    box-shadow:0 30px 90px -20px rgba(0,0,0,.8),0 0 60px rgba(49,183,233,.08),0 1px 0 rgba(255,255,255,.07) inset;
    animation:enter .9s cubic-bezier(.2,.8,.2,1) both}
@keyframes enter{from{opacity:0;transform:translateY(24px) scale(.97)}to{opacity:1;transform:none}}

/* przesuwający się pasek odświeżania (jak w starym monitorze) */
.card::before{content:"";position:absolute;left:0;right:0;top:-30%;height:30%;pointer-events:none;z-index:3;
    background:linear-gradient(to bottom,rgba(49,183,233,0) 0%,rgba(49,183,233,.08) 60%,rgba(120,210,255,.22) 96%,rgba(49,183,233,0) 100%);
    animation:roll 9s linear infinite 1.5s}
@keyframes roll{0%{top:-30%}100%{top:110%}}
.card::after{content:"";position:absolute;inset:0;pointer-events:none;z-index:2;opacity:.5;
    background:repeating-linear-gradient(to bottom,transparent 0 3px,rgba(255,255,255,.022) 3px 4px)}

h1{font-size:clamp(2.2rem,7vw,4.2rem);font-weight:800;letter-spacing:-.02em;line-height:1.05;
    background:linear-gradient(100deg,#ffffff 0%,#31b7e9 35%,#b7a6ff 55%,#ffffff 80%);background-size:250% 100%;
    -webkit-background-clip:text;background-clip:text;color:transparent;animation:shine 6s ease-in-out infinite,glitch 9s infinite 2s;position:relative;display:inline-block}
@keyframes shine{0%,100%{background-position:100% 0}50%{background-position:0 0}}
@keyframes glitch{0%,94%,100%{transform:none;filter:none}95%{transform:translateX(-3px);filter:drop-shadow(3px 0 rgba(255,60,110,.6)) drop-shadow(-3px 0 rgba(40,200,255,.6))}97%{transform:translateX(3px);filter:drop-shadow(-3px 0 rgba(255,60,110,.6)) drop-shadow(3px 0 rgba(40,200,255,.6))}}

.sub{margin-top:.9rem;font-weight:600;font-size:clamp(1rem,2.2vw,1.25rem);color:#a9b8d4;min-height:1.6em}
.sub .cur{display:inline-block;width:2px;height:1.1em;background:var(--blue);margin-left:3px;vertical-align:-.15em;animation:blink 1s steps(1) infinite}
@keyframes blink{50%{opacity:0}}

.art{margin:1.4rem auto 1rem;max-width:620px}
.art svg{width:100%;height:auto;display:block;overflow:visible;filter:drop-shadow(0 0 22px rgba(255,205,108,.14))}

.progress{max-width:420px;margin:.4rem auto 0;text-align:left}
.progress span{font-size:.8rem;font-weight:600;color:#8190ad}
.track{margin-top:.35rem;height:10px;border-radius:99px;background:#1a2240;overflow:hidden}
.fill{height:100%;width:0;border-radius:99px;animation:fill 2.4s cubic-bezier(.3,.7,.2,1) .9s forwards;
    background:repeating-linear-gradient(115deg,var(--blue) 0 12px,var(--blue2) 12px 24px);background-size:34px 100%;
    box-shadow:0 0 14px rgba(49,183,233,.6)}
@keyframes fill{to{width:72%}}
.fill{animation:fill 2.4s cubic-bezier(.3,.7,.2,1) .9s forwards,stripes 1s linear infinite}
@keyframes stripes{to{background-position:34px 0}}

.note{margin-top:1.6rem;font-size:clamp(.85rem,1.8vw,1.05rem);line-height:1.6;color:#8e9cb8;max-width:640px;margin-inline:auto}
.note strong{color:var(--ink)}
.note code{font-family:ui-monospace,Menlo,Consolas,monospace;background:#1a2240;color:#c9d6f5;border-radius:6px;padding:.1em .4em;font-size:.92em}

/* animacje ilustracji */
.hook{transform-origin:320px 56px;animation:swing 4.5s ease-in-out infinite}
@keyframes swing{0%,100%{transform:rotate(-5deg)}50%{transform:rotate(5deg)}}
.g1{transform-origin:62px 62px;animation:spin 8s linear infinite}
.g2{transform-origin:92px 84px;animation:spin 5s linear infinite reverse}
@keyframes spin{to{transform:rotate(360deg)}}
.hand{transform-origin:190px 52px;animation:spin 6s linear infinite}
.cactus{transform-origin:55px 225px;animation:sway 5s ease-in-out infinite}
@keyframes sway{0%,100%{transform:rotate(-2deg)}50%{transform:rotate(2deg)}}
.lamp{animation:lamp 1.2s steps(1) infinite}
@keyframes lamp{0%{fill:#ff5d5d}50%{fill:#ffcd6c}}
.beam{transform-origin:50% 50%;animation:pulse 2s ease-in-out infinite}
@keyframes pulse{50%{opacity:.35}}
.sweep{animation:sweep 5s linear infinite 1s}
@keyframes sweep{0%{transform:translateY(-40px)}100%{transform:translateY(130px)}}
.screenflick{animation:sflick 4s infinite}
@keyframes sflick{0%,92%,100%{opacity:1}94%{opacity:.8}96%{opacity:1}}
.float{animation:floaty 5s ease-in-out infinite}
@keyframes floaty{50%{transform:translateY(-5px)}}

@media (prefers-reduced-motion:reduce){
    *,*::before,*::after{animation:none!important}
    .fill{width:72%}
}
</style>
</head>
<body>
<div class="blob b1"></div><div class="blob b2"></div><div class="blob b3"></div>

<main class="card">
    <h1>@@DOMAIN@@</h1>
    <p class="sub"><span id="typed">Tu powstanie coś niesamowitego...</span><span class="cur"></span></p>

    <div class="art">
    <svg viewBox="0 0 500 270" xmlns="http://www.w3.org/2000/svg" role="img" aria-label="Strona w budowie">
        <defs>
            <clipPath id="scr"><rect x="122" y="102" width="176" height="106" rx="5"/></clipPath>
            <pattern id="lat" width="22" height="22" patternUnits="userSpaceOnUse">
                <path d="M0 0L22 22M22 0L0 22" stroke="#9a89e8" stroke-width="1.6" fill="none"/>
            </pattern>
            <pattern id="stripe" width="12" height="12" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">
                <rect width="6" height="12" fill="#ffcd6c"/><rect x="6" width="6" height="12" fill="#9a89e8"/>
            </pattern>
            <linearGradient id="bar" x1="0" y1="0" x2="0" y2="1">
                <stop offset="0" stop-color="#fff" stop-opacity="0"/><stop offset=".8" stop-color="#fff" stop-opacity=".55"/><stop offset="1" stop-color="#fff" stop-opacity="0"/>
            </linearGradient>
        </defs>

        <!-- ziemia -->
        <line x1="14" y1="250" x2="486" y2="250" stroke="#9a89e8" stroke-width="2.5" stroke-linecap="round"/>

        <!-- zębatki -->
        <g class="float">
            <g class="g1" fill="none" stroke="#ffcd6c"><circle cx="62" cy="62" r="11" stroke-width="7" stroke-dasharray="5 4.3"/><circle cx="62" cy="62" r="7" stroke-width="3"/></g>
            <g class="g2" fill="none" stroke="#ffcd6c"><circle cx="92" cy="84" r="7.5" stroke-width="5" stroke-dasharray="3.5 3"/><circle cx="92" cy="84" r="4.5" stroke-width="2.5"/></g>
        </g>
        <!-- zegar -->
        <g class="float" style="animation-delay:-2s">
            <circle cx="190" cy="52" r="16" fill="#131a30" stroke="#ffcd6c" stroke-width="4"/>
            <line x1="190" y1="52" x2="190" y2="42" stroke="#9a89e8" stroke-width="2" stroke-linecap="round" class="hand"/>
            <line x1="190" y1="52" x2="197" y2="55" stroke="#9a89e8" stroke-width="2" stroke-linecap="round"/>
            <path d="M212 46h20M216 54h16" stroke="#7fa2ff" stroke-width="1.6" stroke-linecap="round"/>
        </g>
        <!-- lupa -->
        <g class="float" style="animation-delay:-3s" fill="none" stroke="#ffcd6c" stroke-width="3.5" stroke-linecap="round">
            <circle cx="262" cy="82" r="8"/><line x1="256" y1="88" x2="248" y2="97"/><line x1="258" y1="82" x2="266" y2="82" stroke-width="2"/>
        </g>
        <!-- kreski dekoracyjne -->
        <path d="M30 108h50M392 128h42" stroke="#9a89e8" stroke-width="2" stroke-linecap="round"/>

        <!-- monitor -->
        <rect x="112" y="92" width="196" height="124" rx="10" fill="#131a30" stroke="#9a89e8" stroke-width="3"/>
        <rect x="122" y="102" width="176" height="106" rx="5" fill="#ffcd6c"/>
        <g clip-path="url(#scr)">
            <g class="screenflick">
                <g stroke="#ffa16c" stroke-width="3" stroke-linecap="round" opacity=".9"><line x1="150" y1="168" x2="178" y2="140"/><line x1="165" y1="184" x2="193" y2="156"/></g>
                <!-- linie skanowania -->
                <g stroke="#000" stroke-opacity=".16" stroke-width="1">
                    <path d="M122 106h176M122 110h176M122 114h176M122 118h176M122 122h176M122 126h176M122 130h176M122 134h176M122 138h176M122 142h176M122 146h176M122 150h176M122 154h176M122 158h176M122 162h176M122 166h176M122 170h176M122 174h176M122 178h176M122 182h176M122 186h176M122 190h176M122 194h176M122 198h176M122 202h176M122 206h176"/>
                </g>
                <!-- pasek odświeżania -->
                <rect class="sweep" x="122" y="102" width="176" height="36" fill="url(#bar)"/>
            </g>
        </g>
        <rect x="194" y="216" width="32" height="22" fill="#131a30" stroke="#9a89e8" stroke-width="3"/>
        <rect x="166" y="238" width="88" height="9" rx="4.5" fill="#131a30" stroke="#9a89e8" stroke-width="3"/>

        <!-- drabina -->
        <g stroke="#9a89e8" stroke-width="2.5" stroke-linecap="round">
            <line x1="92" y1="140" x2="92" y2="248"/><line x1="112" y1="140" x2="112" y2="248"/>
            <path d="M92 150h20M92 163h20M92 176h20M92 189h20M92 202h20M92 215h20M92 228h20"/>
        </g>

        <!-- kaktus -->
        <g class="cactus">
            <rect x="48" y="188" width="14" height="40" rx="7" fill="#6cdd6c" stroke="#50aa50" stroke-width="2"/>
            <path d="M48 206v-10a5 5 0 0 0-10 0v8a8 8 0 0 0 8 8h2" fill="none" stroke="#50aa50" stroke-width="7" stroke-linecap="round"/>
            <path d="M62 200v-8a5 5 0 0 1 10 0v6a8 8 0 0 1-8 8h-2" fill="none" stroke="#50aa50" stroke-width="7" stroke-linecap="round"/>
            <path d="M48 206v-10a5 5 0 0 0-10 0v8a8 8 0 0 0 8 8h2" fill="none" stroke="#6cdd6c" stroke-width="3.5" stroke-linecap="round"/>
            <path d="M62 200v-8a5 5 0 0 1 10 0v6a8 8 0 0 1-8 8h-2" fill="none" stroke="#6cdd6c" stroke-width="3.5" stroke-linecap="round"/>
        </g>
        <path d="M38 226h34l-4 24H42z" fill="#ffcd6c" stroke="#9a89e8" stroke-width="2.5" stroke-linejoin="round"/>
        <rect x="35" y="222" width="40" height="7" rx="2" fill="#ffcd6c" stroke="#9a89e8" stroke-width="2.5"/>

        <!-- żuraw -->
        <rect x="380" y="46" width="22" height="204" fill="url(#lat)" stroke="#9a89e8" stroke-width="2.5"/>
        <rect x="270" y="38" width="170" height="18" fill="url(#lat)" stroke="#9a89e8" stroke-width="2.5"/>
        <rect x="270" y="56" width="62" height="5" fill="#ffcd6c"/>
        <rect x="414" y="56" width="26" height="12" fill="#9a89e8"/>
        <circle class="lamp" cx="391" cy="31" r="5" fill="#ff5d5d"/>
        <circle class="beam" cx="391" cy="31" r="11" fill="#ff5d5d" opacity=".25"/>

        <!-- wiszący obrazek -->
        <g class="hook">
            <line x1="320" y1="56" x2="320" y2="104" stroke="#9a89e8" stroke-width="2"/>
            <path d="M320 104l-22 14M320 104l22 14" stroke="#9a89e8" stroke-width="2" fill="none"/>
            <circle cx="320" cy="104" r="4.5" fill="#9a89e8"/>
            <g transform="rotate(-8 320 140)">
                <rect x="294" y="116" width="52" height="40" rx="5" fill="#131a30" stroke="#9a89e8" stroke-width="3"/>
                <rect x="300" y="122" width="40" height="28" rx="2" fill="#1d2b55"/>
                <polygon points="302,148 316,130 324,141 330,134 338,148" fill="#131a30" stroke="#7fa2ff" stroke-width="1.6" stroke-linejoin="round"/>
                <circle cx="333" cy="128" r="3.5" fill="#131a30" stroke="#7fa2ff" stroke-width="1.6"/>
            </g>
        </g>

        <!-- pachołek i barierka -->
        <polygon points="428,214 438,250 418,250" fill="#ffcd6c" stroke="#9a89e8" stroke-width="2.5" stroke-linejoin="round"/>
        <path d="M424 232h8l1.5 6h-11z" fill="#9a89e8"/>
        <rect x="410" y="248" width="36" height="4" rx="2" fill="#ffcd6c" stroke="#9a89e8" stroke-width="1.5"/>
        <g stroke="#ffcd6c" stroke-width="3" stroke-linecap="round" fill="none">
            <path d="M452 250l3-22M486 250l-3-22M452 232h34M452 240h34"/>
            <rect x="450" y="224" width="38" height="8" fill="url(#stripe)" stroke="none"/>
        </g>
        <!-- trawka -->
        <path d="M356 250c2-6 6-6 8 0" fill="#6cdd6c" stroke="#50aa50" stroke-width="2" stroke-linecap="round"/>
    </svg>
    </div>

    <div class="progress">
        <span>Budowa w toku</span>
        <div class="track"><div class="fill"></div></div>
    </div>

    <p class="note">Aby zmienić tę stronę, <strong>usuń index.html</strong> oraz wgraj pliki swojej strony do katalogu <code>@@FOLDER@@</code>. Następnie odśwież stronę w przeglądarce.</p>
</main>

<script>
(function () {
    var el = document.getElementById('typed');
    var full = el.textContent;
    if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    el.textContent = '';
    var i = 0;
    setTimeout(function t() {
        el.textContent = full.slice(0, ++i);
        if (i < full.length) setTimeout(t, 45);
    }, 900);
})();
</script>
</body>
</html>
FIUK_TEMPLATE
}

render_index() { # plik_docelowy folder_strony
    local tpl
    if [[ -f "$TEMPLATE_FILE" ]]; then
        tpl="$(cat "$TEMPLATE_FILE")"
    else
        tpl="$(template_html)"
    fi
    tpl="${tpl//@@DOMAIN@@/$DOMAIN}"
    tpl="${tpl//@@FOLDER@@/$2}"
    tpl="${tpl//@@DATE@@/$(date '+%d.%m.%Y %H:%M')}"
    printf '%s\n' "$tpl" > "$1"
}

if [[ "${1:-}" == "--export-template" ]]; then
    OUT="${2:-$TEMPLATE_FILE}"
    template_html > "$OUT" && echo "${GREEN}✔${RESET} Szablon zapisany: $OUT"
    echo "  Edytuj go — nowe strony będą używać tego pliku."
    exit 0
fi

while true; do
    header

    echo " ${WHITE}[1]${RESET} Utwórz nową stronę"
    echo " ${WHITE}[2]${RESET} Lista wszystkich stron Apache"
    echo " ${WHITE}[3]${RESET} Podgląd konfiguracji strony"
    echo " ${WHITE}[4]${RESET} Włącz / wyłącz stronę"
    echo " ${WHITE}[5]${RESET} Dostęp tylko przez domenę ${GRAY}(blokada IP)${RESET}"
    echo " ${WHITE}[6]${RESET} Usuń stronę ${GRAY}(tylko FIUK CYBER)${RESET}"
    echo " ${WHITE}[7]${RESET} Podgląd logów"
    echo " ${WHITE}[8]${RESET} Backupy ${GRAY}(numerowane, przywracanie)${RESET}"
    echo " ${WHITE}[9]${RESET} Diagnostyka Apache"
    echo " ${WHITE}[0]${RESET} Wyjście"
    echo
    read -rp " ${ORANGE}›${RESET} Wybierz opcję: " OPTION

    case "$OPTION" in
        1) create_site ;;
        2) list_sites ;;
        3) view_site ;;
        4) toggle_site ;;
        5) lock_domain ;;
        6) delete_site ;;
        7) show_logs ;;
        8) backups_menu ;;
        9) diagnostics ;;
        0) clear; exit 0 ;;
        *) warn "Nieznana opcja."; sleep 1 ;;
    esac
done
