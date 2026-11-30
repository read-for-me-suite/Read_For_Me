#!/usr/bin/env bash
# =============================================================================
# Module : PI_5_Wifi_Hot_Spot_configuration.sh
# Description :
#   Configure et vérifie un hotspot Wi-Fi sur Raspberry Pi 5 destiné à
#   accueillir un ESP32 WROOM-32D équipé d'un capteur DS18B20.
#
#   Le Raspberry Pi 5 joue le rôle de point d'accès Wi-Fi (AP).
#   L'ESP32 s'y connecte en mode Station (STA) et expose la température
#   via HTTP sur les routes :
#     - GET /     : interface web HTML (humain)
#     - GET /api  : valeur brute texte  (script Python)
#
#   Le nom mDNS de l'ESP32 est "thermo" → http://thermo.local
#   (résolu par avahi-daemon côté Pi 5)
#
# Modes disponibles :
#   setup   : applique la configuration complète du hotspot
#   check   : vérifie l'état du hotspot et des services
#   sysinfo : affiche les informations système utiles au diagnostic
#
# Services utilisés :
#   - hostapd     : démon point d'accès Wi-Fi (AP)
#   - dnsmasq     : serveur DHCP pour les clients Wi-Fi
#   - dhcpcd      : configuration IP statique de wlan0
#                   (valable sur Raspberry Pi OS Bullseye et antérieur)
#   - avahi-daemon: résolution mDNS (.local) pour http://thermo.local
#
# Fichiers modifiés :
#   - /etc/hostapd/hostapd.conf
#   - /etc/default/hostapd
#   - /etc/dnsmasq.conf
#   - /etc/dhcpcd.conf
#
# Compatibilité :
#   - Raspberry Pi OS Bullseye  : testé, dhcpcd natif
#   - Raspberry Pi OS Bookworm  : dhcpcd remplacé par NetworkManager,
#                                  un avertissement est émis si Bookworm est
#                                  détecté (voir fonction check_os_version)
#
# Prérequis matériels :
#   - Raspberry Pi 5 avec module Wi-Fi intégré (interface wlan0)
#   - ESP32 WROOM-32D avec firmware ThermoWifi_MHK.ino v1.1+
#
# Usage :
#   sudo ./PI_5_Wifi_Hot_Spot_configuration.sh setup
#   sudo ./PI_5_Wifi_Hot_Spot_configuration.sh check
#   sudo ./PI_5_Wifi_Hot_Spot_configuration.sh sysinfo
#
# Projet : My Human Kit - IMT 2025
# =============================================================================
# __version__ = "2.1"
# __date__    = "2026-11-30"
# Modifications v2.1 :
#   - NetworkManager : wlan0 déclaré non géré de façon PERMANENTE via
#     /etc/NetworkManager/conf.d/99-wlan0-hotspot.conf. La commande
#     "nmcli device set wlan0 managed no" seule était perdue à chaque
#     redémarrage : NetworkManager reprenait wlan0 une seconde après le
#     démarrage de hostapd et le point d'accès tombait (constaté dans les
#     journaux du 04/06/2026 et du 26/11/2026). Correction validée le
#     30/11/2026 : point d'accès actif et ESP32 connecté après redémarrage.
# Modifications 2026-06-04 :
#   - Ajout de enable_services (activation des services au démarrage)
# Modifications v2.0 :
#   - Ajout du mode "sysinfo" (informations système détaillées)
#   - Ajout vérification version OS (Bullseye vs Bookworm)
#   - Ajout vérification et installation d'avahi-daemon (mDNS thermo.local)
#   - Ajout vérification des versions des outils clés
#   - Ajout vérification du pilote Wi-Fi et des capacités AP
#   - Ajout test de connectivité ping vers l'ESP32 dans check
#   - Ajout vérification du bail DHCP accordé à l'ESP32
#   - Ajout vérification du port 53 DNS et port 67 DHCP
#   - Correction encodage : fichier converti en LF (Unix)
# =============================================================================

# Arrêt immédiat sur variable non définie (sécurité)
set -u

# =============================================================================
# PARAMÈTRES DU HOTSPOT
# IMPORTANT : SSID et PASSPHRASE doivent correspondre exactement aux valeurs
# définies dans ThermoWifi_MHK.ino (variables ssid et password)
# =============================================================================
WIFI_IFACE="wlan0"
SSID="RPI-HOTSPOT"
PASSPHRASE="Test12345678"   # Doit correspondre à password= dans le .ino
COUNTRY_CODE="FR"
CHANNEL="6"                 # Canal 2.4 GHz (802.11 b/g), compatible ESP32

# --- Adressage IP du réseau hotspot ---
AP_IP="192.168.50.1"        # IP fixe du Pi 5 sur wlan0 (passerelle du réseau)
AP_CIDR="192.168.50.1/24"   # Notation CIDR pour dhcpcd
DHCP_START="192.168.50.10"  # Première IP distribuée aux clients (ESP32, etc.)
DHCP_END="192.168.50.100"   # Dernière IP distribuable
DHCP_MASK="255.255.255.0"   # Masque de sous-réseau /24
DHCP_LEASE="24h"            # Durée du bail DHCP

# =============================================================================
# CHEMINS DES FICHIERS DE CONFIGURATION
# =============================================================================
HOSTAPD_CONF="/etc/hostapd/hostapd.conf"
HOSTAPD_DEFAULT="/etc/default/hostapd"
DNSMASQ_CONF="/etc/dnsmasq.conf"
DHCPCD_CONF="/etc/dhcpcd.conf"

# Marqueurs pour délimiter le bloc géré par ce script dans dhcpcd.conf
DHCPCD_BEGIN_MARKER="# --- HOTSPOT_PI5_BEGIN ---"
DHCPCD_END_MARKER="# --- HOTSPOT_PI5_END ---"

# =============================================================================
# FONCTIONS UTILITAIRES D'AFFICHAGE
# =============================================================================

# Séparateur visuel horizontal
print_sep() {
    echo "=================================================================="
}

# Message informatif standard
info() {
    echo "[INFO] $*"
}

# Message succès
ok() {
    echo "[OK]   $*"
}

# Avertissement non bloquant
warn() {
    echo "[WARN] $*"
}

# Erreur (vers stderr)
err() {
    echo "[ERREUR] $*" >&2
}

# Titre de section mis en valeur
section() {
    echo
    print_sep
    echo ">>> $*"
    print_sep
}

# =============================================================================
# VÉRIFICATION DES PRÉREQUIS
# =============================================================================

# Vérifie que le script est lancé en root (sudo)
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        err "Ce script doit être exécuté avec sudo ou en root."
        err "Usage : sudo $0 {setup|check|sysinfo}"
        exit 1
    fi
}

# Sauvegarde horodatée d'un fichier de configuration avant modification
backup_file() {
    local file_path="$1"

    if [ -f "$file_path" ]; then
        local backup_path="${file_path}.bak.$(date +%Y%m%d_%H%M%S)"
        cp -a "$file_path" "$backup_path"
        ok "Sauvegarde créée : $backup_path"
    else
        warn "Aucune sauvegarde créée pour $file_path (fichier absent)."
    fi
}

# Exécute une commande avec affichage du résultat (succès/échec)
run_cmd() {
    local description="$1"
    shift

    info "$description"
    if "$@"; then
        ok "$description : terminé"
        return 0
    else
        err "$description : échec (code $?)"
        return 1
    fi
}

# =============================================================================
# VÉRIFICATION DE LA VERSION DU SYSTÈME D'EXPLOITATION
# Détecte Bullseye (dhcpcd natif) vs Bookworm (NetworkManager)
# =============================================================================
check_os_version() {
    section "Version du système d'exploitation"

    if [ -f /etc/os-release ]; then
        # Lecture des informations de version
        . /etc/os-release
        echo "Système    : $PRETTY_NAME"
        echo "Codename   : ${VERSION_CODENAME:-inconnu}"

        # Noyau Linux en cours d'exécution
        echo "Noyau      : $(uname -r)"
        echo "Architecture : $(uname -m)"

        # Avertissement si Bookworm détecté (dhcpcd déprécié)
        case "${VERSION_CODENAME:-}" in
            bookworm|trixie)
                warn "Bookworm détecté : dhcpcd est déprécié sur cette version."
                warn "NetworkManager est le gestionnaire réseau par défaut."
                warn "Ce script utilise dhcpcd : vérifiez qu'il est bien installé"
                warn "et que NetworkManager ne gère pas wlan0 en parallèle."
                ;;
            bullseye|buster)
                ok "Raspberry Pi OS ${VERSION_CODENAME} : dhcpcd est le gestionnaire natif."
                ;;
            *)
                warn "Version OS non reconnue (${VERSION_CODENAME:-?})."
                warn "Vérifiez manuellement la compatibilité avec dhcpcd."
                ;;
        esac
    else
        warn "/etc/os-release absent : impossible de déterminer la version OS."
    fi
}

# =============================================================================
# INFORMATIONS SYSTÈME DÉTAILLÉES
# Affiche versions des outils, état du matériel Wi-Fi, capacités AP
# =============================================================================
show_sysinfo() {
    section "INFORMATIONS SYSTÈME - DIAGNOSTIC COMPLET"

    # --- Version OS ---
    check_os_version

    # --- Versions des outils clés ---
    section "Versions des outils réseau"

    # hostapd : point d'accès Wi-Fi
    if command -v hostapd >/dev/null 2>&1; then
        echo "hostapd    : $(hostapd -v 2>&1 | head -1)"
    else
        warn "hostapd    : non installé"
    fi

    # dnsmasq : serveur DHCP
    if command -v dnsmasq >/dev/null 2>&1; then
        echo "dnsmasq    : $(dnsmasq --version 2>&1 | head -1)"
    else
        warn "dnsmasq    : non installé"
    fi

    # dhcpcd : gestion IP statique
    if command -v dhcpcd >/dev/null 2>&1; then
        echo "dhcpcd     : $(dhcpcd --version 2>&1 | head -1)"
    else
        warn "dhcpcd     : non installé (normal sur Bookworm)"
    fi

    # avahi-daemon : résolution mDNS (.local)
    if command -v avahi-daemon >/dev/null 2>&1; then
        echo "avahi      : $(avahi-daemon --version 2>&1 | head -1)"
    else
        warn "avahi-daemon : non installé → http://thermo.local ne sera pas résolu"
    fi

    # iw : outil d'interrogation du Wi-Fi
    if command -v iw >/dev/null 2>&1; then
        echo "iw         : $(iw --version 2>&1)"
    else
        warn "iw         : non installé"
    fi

    # ip : outil de gestion des interfaces réseau
    if command -v ip >/dev/null 2>&1; then
        echo "ip (iproute2) : $(ip -V 2>&1)"
    else
        warn "ip (iproute2) : non installé"
    fi

    # nmcli : NetworkManager (présent sur Bookworm)
    if command -v nmcli >/dev/null 2>&1; then
        echo "nmcli      : $(nmcli --version 2>&1)"
    else
        info "nmcli      : absent (normal sur Bullseye)"
    fi

    # python3 : nécessaire pour le script de test
    if command -v python3 >/dev/null 2>&1; then
        echo "python3    : $(python3 --version 2>&1)"
    else
        warn "python3    : non installé"
    fi

    # curl : utile pour tester manuellement l'API ESP32
    if command -v curl >/dev/null 2>&1; then
        echo "curl       : $(curl --version 2>&1 | head -1)"
    else
        warn "curl       : non installé (apt-get install curl)"
    fi

    # --- Matériel Wi-Fi ---
    section "Matériel Wi-Fi"

    # Détection du chipset Wi-Fi (via lspci ou lsusb selon la carte)
    echo "Périphériques PCI Wi-Fi :"
    if command -v lspci >/dev/null 2>&1; then
        lspci 2>/dev/null | grep -i wireless || echo "  (aucun trouvé via lspci)"
    else
        echo "  lspci non disponible"
    fi

    echo "Périphériques USB Wi-Fi :"
    if command -v lsusb >/dev/null 2>&1; then
        lsusb 2>/dev/null | grep -i wireless || echo "  (aucun trouvé via lsusb)"
    else
        echo "  lsusb non disponible"
    fi

    # Informations sur le pilote de l'interface wlan0
    echo
    echo "Pilote de ${WIFI_IFACE} :"
    if [ -e "/sys/class/net/${WIFI_IFACE}/device/driver" ]; then
        readlink -f "/sys/class/net/${WIFI_IFACE}/device/driver" || true
    else
        warn "Impossible de lire le pilote de ${WIFI_IFACE}"
    fi

    # --- Capacités AP de l'interface ---
    section "Capacités Wi-Fi de ${WIFI_IFACE}"

    echo "Modes supportés par ${WIFI_IFACE} :"
    if command -v iw >/dev/null 2>&1; then
        # Liste les modes (AP, managed, monitor, etc.)
        iw phy "$(iw dev "${WIFI_IFACE}" info 2>/dev/null | grep wiphy | awk '{print "phy"$2}')" \
            info 2>/dev/null | grep -A5 "Supported interface modes" || \
            warn "Impossible de lire les modes supportés"

        echo
        echo "Fréquences / canaux disponibles :"
        iw phy "$(iw dev "${WIFI_IFACE}" info 2>/dev/null | grep wiphy | awk '{print "phy"$2}')" \
            info 2>/dev/null | grep "MHz" | head -20 || \
            warn "Impossible de lire les fréquences"
    else
        warn "iw non disponible"
    fi

    # --- Interfaces réseau ---
    section "Interfaces réseau actuelles"
    ip a || true

    # --- Table de routage ---
    section "Table de routage"
    ip route || true

    # --- Résumé mémoire et charge système ---
    section "Ressources système"
    echo "Mémoire :"
    free -h
    echo
    echo "Charge CPU (uptime) :"
    uptime
    echo
    echo "Espace disque :"
    df -h / 2>/dev/null || true
}

# =============================================================================
# INSTALLATION DES PAQUETS NÉCESSAIRES
# =============================================================================
install_packages() {
    section "Installation des paquets nécessaires"

    apt-get update -q

    # hostapd    : point d'accès Wi-Fi
    # dnsmasq    : serveur DHCP pour les clients
    # dhcpcd5    : configuration IP statique (Bullseye)
    # iw         : outil de diagnostic Wi-Fi
    # avahi-daemon + avahi-utils : résolution mDNS (http://thermo.local)
    apt-get install -y hostapd dnsmasq dhcpcd5 iw avahi-daemon avahi-utils

    ok "Paquets installés ou déjà présents."
    info "Note : avahi-daemon est nécessaire pour résoudre http://thermo.local"
}

# =============================================================================
# DÉSACTIVATION DES SERVICES CONFLICTUELS
# wpa_supplicant remet wlan0 en mode client (managed), il faut le neutraliser
# =============================================================================
disable_conflicting_services() {
    section "Désactivation des services pouvant perturber le hotspot"

    # wpa_supplicant gère la connexion WiFi en mode client (STA).
    # En mode AP (hotspot), il doit être complètement désactivé
    # pour que hostapd prenne le contrôle exclusif de wlan0.
    systemctl stop    wpa_supplicant 2>/dev/null || true
    systemctl disable wpa_supplicant 2>/dev/null || true
    systemctl mask    wpa_supplicant 2>/dev/null || true
    ok "wpa_supplicant neutralisé."

    # Si NetworkManager est présent (Bookworm), lui demander explicitement
    # de ne pas gérer wlan0 (sinon il entre en conflit avec hostapd)
    if command -v nmcli >/dev/null 2>&1; then
        # Effet immédiat (perdu au redémarrage)
        nmcli device set "$WIFI_IFACE" managed no 2>/dev/null || true
        # Effet permanent (v2.1) : fichier lu par NetworkManager à chaque
        # démarrage. Sans lui, NetworkManager reprend wlan0 au boot et le
        # point d'accès tombe une seconde après son activation.
        mkdir -p /etc/NetworkManager/conf.d
        printf '[keyfile]\nunmanaged-devices=interface-name:%s\n' "$WIFI_IFACE" \
            > /etc/NetworkManager/conf.d/99-wlan0-hotspot.conf
        ok "NetworkManager : ${WIFI_IFACE} marqué comme non géré (immédiat et permanent)."
    else
        info "nmcli absent : étape NetworkManager ignorée (normal sur Bullseye)."
    fi
}

# =============================================================================
# CONFIGURATION HOSTAPD
# hostapd gère le point d'accès Wi-Fi (mode AP)
# Paramètres : 802.11g, WPA2-PSK, canal 6, compatible ESP32 WROOM-32D
# =============================================================================
write_hostapd_config() {
    section "Écriture de la configuration hostapd"

    backup_file "$HOSTAPD_CONF"
    backup_file "$HOSTAPD_DEFAULT"

    mkdir -p /etc/hostapd

    # --- Fichier de configuration principal ---
    # ieee80211n=0 et wmm_enabled=0 : mode 802.11g pur pour compatibilité
    # maximale avec l'ESP32 WROOM-32D (qui supporte b/g/n mais se comporte
    # parfois mieux en 802.11g sur certains firmwares)
    cat > "$HOSTAPD_CONF" <<EOF
# Généré automatiquement par PI_5_Wifi_Hot_Spot_configuration.sh v2.1
# Ne pas modifier manuellement - relancer le script setup pour régénérer

country_code=${COUNTRY_CODE}
interface=${WIFI_IFACE}
driver=nl80211

# SSID du réseau hotspot (doit correspondre à ssid= dans ThermoWifi_MHK.ino)
ssid=${SSID}

# Mode 802.11g (2.4 GHz) - Compatible ESP32 WROOM-32D
hw_mode=g
channel=${CHANNEL}

# Mode 802.11n désactivé pour compatibilité maximale ESP32
ieee80211n=0
wmm_enabled=0

# Diffusion du SSID (non masqué)
ignore_broadcast_ssid=0

# Authentification WPA2-PSK (AES/CCMP)
auth_algs=1
wpa=2
wpa_passphrase=${PASSPHRASE}
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
EOF

    # --- Fichier de pointage vers la configuration ---
    cat > "$HOSTAPD_DEFAULT" <<EOF
# Généré par PI_5_Wifi_Hot_Spot_configuration.sh v2.1
DAEMON_CONF="${HOSTAPD_CONF}"
EOF

    ok "Configuration hostapd écrite dans ${HOSTAPD_CONF}."
}

# =============================================================================
# CONFIGURATION DNSMASQ
# dnsmasq distribue les adresses IP aux clients Wi-Fi (DHCP)
# Le DNS est désactivé (port=0) car non nécessaire pour ce réseau local
# La résolution mDNS (thermo.local) est assurée par avahi-daemon
# =============================================================================
write_dnsmasq_config() {
    section "Écriture de la configuration dnsmasq (DHCP)"

    backup_file "$DNSMASQ_CONF"

    cat > "$DNSMASQ_CONF" <<EOF
# Généré automatiquement par PI_5_Wifi_Hot_Spot_configuration.sh v2.1
# Ne pas modifier manuellement - relancer le script setup pour régénérer

# DNS désactivé (port=0) : ce réseau est autonome, pas d'accès Internet
# La résolution mDNS (http://thermo.local) est gérée par avahi-daemon
port=0

# Interface DHCP : uniquement wlan0 (ne pas toucher eth0)
interface=${WIFI_IFACE}

# bind-dynamic : s'adapte aux interfaces qui apparaissent/disparaissent
bind-dynamic

# Plage DHCP : adresses IP distribuées aux clients (dont l'ESP32)
# Format : <début>,<fin>,<masque>,<durée du bail>
dhcp-range=${DHCP_START},${DHCP_END},${DHCP_MASK},${DHCP_LEASE}

# Mode autoritaire : répond immédiatement sans attendre d'autres serveurs DHCP
dhcp-authoritative

# Journalisation des échanges DHCP (utile pour voir l'IP reçue par l'ESP32)
log-dhcp
EOF

    ok "Configuration dnsmasq écrite dans ${DNSMASQ_CONF}."
}

# =============================================================================
# CONFIGURATION DHCPCD
# Fixe l'adresse IP statique du Pi sur wlan0 (192.168.50.1)
# Cette approche est valable sur Bullseye ; sur Bookworm, utiliser nmcli
# =============================================================================
write_dhcpcd_config() {
    section "Mise à jour de ${DHCPCD_CONF} (IP statique du Pi)"

    backup_file "$DHCPCD_CONF"

    # Suppression de tout ancien bloc géré par ce script
    # (évite les doublons en cas de relance du setup)
    sed -i "/^${DHCPCD_BEGIN_MARKER}$/,/^${DHCPCD_END_MARKER}$/d" "$DHCPCD_CONF"

    # Ajout du bloc de configuration IP statique
    cat >> "$DHCPCD_CONF" <<EOF

${DHCPCD_BEGIN_MARKER}
# Configuration IP statique de wlan0 pour le hotspot Pi 5
# Généré par PI_5_Wifi_Hot_Spot_configuration.sh v2.1
interface ${WIFI_IFACE}
static ip_address=${AP_CIDR}
nohook wpa_supplicant
${DHCPCD_END_MARKER}
EOF

    ok "IP fixe ${AP_CIDR} ajoutée à ${DHCPCD_CONF}."
}

# =============================================================================
# CONFIGURATION AVAHI-DAEMON (mDNS)
# Nécessaire pour résoudre http://thermo.local depuis le Pi 5
# L'ESP32 annonce son nom "thermo" via mDNS (ESPmDNS.h)
# =============================================================================
configure_avahi() {
    section "Configuration d'avahi-daemon (résolution mDNS)"

    if ! command -v avahi-daemon >/dev/null 2>&1; then
        warn "avahi-daemon non trouvé - http://thermo.local ne sera pas résolu."
        warn "Installez-le avec : apt-get install avahi-daemon"
        return 1
    fi

    # Activation et démarrage d'avahi-daemon
    systemctl enable avahi-daemon
    systemctl start  avahi-daemon

    # Vérification que l'interface wlan0 n'est pas exclue de avahi
    # (certaines configurations blacklistent des interfaces)
    local avahi_conf="/etc/avahi/avahi-daemon.conf"
    if [ -f "$avahi_conf" ]; then
        if grep -q "^deny-interfaces" "$avahi_conf"; then
            warn "avahi-daemon.conf contient une règle deny-interfaces."
            warn "Vérifiez que wlan0 n'est pas exclu :"
            grep "deny-interfaces" "$avahi_conf"
        else
            ok "avahi-daemon.conf : pas d'exclusion d'interface détectée."
        fi
    fi

    ok "avahi-daemon actif. http://thermo.local sera résolu quand l'ESP32 sera connecté."
}

# =============================================================================
# ACTIVATION DES SERVICES AU DÉMARRAGE
# =============================================================================

# Ajout du 4 juin par Baptiste
enable_services() {
    section "Activation des services au démarrage (systemctl enable)"

    systemctl unmask hostapd
    systemctl enable hostapd
    systemctl enable dnsmasq
    systemctl enable dhcpcd
    systemctl enable avahi-daemon

    ok "Services activés : hostapd, dnsmasq, dhcpcd, avahi-daemon."
}

# =============================================================================
# REDÉMARRAGE ORDONNÉ DES SERVICES
# L'ordre est important :
#   1. dhcpcd   → fixe l'IP 192.168.50.1 sur wlan0
#   2. ip link  → s'assure que wlan0 est bien montée
#   3. hostapd  → bascule wlan0 en mode AP et diffuse le SSID
#   4. dnsmasq  → démarre le serveur DHCP sur wlan0
#   5. avahi    → démarre la résolution mDNS
# =============================================================================
restart_services() {
    section "Redémarrage ordonné des services réseau"

    # Arrêt propre dans l'ordre inverse pour éviter les états incohérents
    systemctl stop avahi-daemon 2>/dev/null || true
    systemctl stop dnsmasq      2>/dev/null || true
    systemctl stop hostapd      2>/dev/null || true

    # dhcpcd applique l'IP statique sur wlan0
    systemctl restart dhcpcd
    sleep 2  # Laisser dhcpcd configurer l'interface avant de démarrer hostapd

    # S'assurer que l'interface est bien montée
    ip link set "$WIFI_IFACE" up

    # hostapd bascule wlan0 en mode AP et commence à diffuser le SSID
    systemctl restart hostapd
    sleep 1

    # dnsmasq démarre le serveur DHCP sur wlan0 (doit être après hostapd)
    systemctl restart dnsmasq

    # avahi-daemon pour la résolution mDNS (thermo.local)
    systemctl restart avahi-daemon

    ok "Services redémarrés dans l'ordre (dhcpcd → hostapd → dnsmasq → avahi)."
}

# =============================================================================
# RÉSUMÉ DE LA CONFIGURATION APPLIQUÉE
# =============================================================================
show_setup_summary() {
    section "RÉSUMÉ DE LA CONFIGURATION APPLIQUÉE"
    echo "Interface Wi-Fi : $WIFI_IFACE"
    echo "SSID            : $SSID"
    echo "Mot de passe    : $PASSPHRASE"
    echo "Canal           : $CHANNEL (2.4 GHz, 802.11g)"
    echo "IP du Pi 5      : $AP_IP  (passerelle du réseau hotspot)"
    echo "Plage DHCP      : ${DHCP_START} → ${DHCP_END}"
    echo "Durée des baux  : $DHCP_LEASE"
    echo "Résolution mDNS : avahi-daemon (http://thermo.local)"
    print_sep
    echo "L'ESP32 recevra une IP dans la plage 192.168.50.x"
    echo "Le Pi 5 répond sur http://192.168.50.1"
    echo "L'ESP32 est joignable sur http://thermo.local ou http://192.168.50.x"
    echo "API température : http://thermo.local/api"
    print_sep
    echo
    echo "Commandes utiles après démarrage de l'ESP32 :"
    echo "  sudo $0 check          # Vérification complète"
    echo "  sudo $0 sysinfo        # Informations système"
    echo "  avahi-browse -a        # Lister les services mDNS détectés"
    echo "  python3 test_esp32.py  # Test de communication avec l'ESP32"
    echo
}

# =============================================================================
# VÉRIFICATION COMPLÈTE DE L'ÉTAT DU HOTSPOT
# =============================================================================
check_hotspot() {
    section "VÉRIFICATION DE LA CONFIGURATION HOTSPOT Pi 5"

    # --- 1. Version OS ---
    check_os_version

    # --- 2. État des services systemd ---
    section "État des services"
    for service in hostapd dnsmasq dhcpcd avahi-daemon; do
        echo "--- $service ---"
        systemctl status "$service" --no-pager -l 2>/dev/null || true
        echo
    done

    # --- 3. État de l'interface Wi-Fi ---
    section "Interface ${WIFI_IFACE}"
    ip a show "$WIFI_IFACE" || true
    echo
    iw dev "$WIFI_IFACE" info 2>/dev/null || true

    # --- 4. Stations (clients) connectées ---
    section "Stations connectées au hotspot"
    iw dev "$WIFI_IFACE" station dump 2>/dev/null || true

    # --- 5. Baux DHCP accordés (cherche le fichier de baux dnsmasq) ---
    section "Baux DHCP accordés (clients connectés)"
    local lease_file=""
    for f in /var/lib/misc/dnsmasq.leases /tmp/dnsmasq.leases /var/lib/dnsmasq/dnsmasq.leases; do
        if [ -f "$f" ]; then
            lease_file="$f"
            break
        fi
    done

    if [ -n "$lease_file" ]; then
        echo "Fichier de baux : $lease_file"
        echo "Format : <expiration> <MAC> <IP> <hostname> <identifiant>"
        cat "$lease_file"

        # Mise en évidence de l'ESP32 si présent
        if grep -i "thermo\|esp" "$lease_file" 2>/dev/null; then
            ok "Un client nommé 'thermo' ou 'esp' est présent dans les baux DHCP."
        else
            warn "Aucun client nommé 'thermo' ou 'esp' dans les baux (ESP32 peut-être pas encore connecté)."
        fi
    else
        warn "Fichier de baux DHCP introuvable."
        info "Si dnsmasq vient d'être démarré, patientez que l'ESP32 se connecte."
    fi

    # --- 6. Test de connectivité vers l'ESP32 ---
    section "Test de connectivité réseau vers l'ESP32"

    # Récupération de l'IP de l'ESP32 depuis les baux DHCP
    local esp_ip=""
    if [ -n "$lease_file" ]; then
        # Extrait la 3e colonne (IP) du fichier de baux
        esp_ip=$(awk '{print $3}' "$lease_file" 2>/dev/null | head -1)
    fi

    if [ -n "$esp_ip" ]; then
        info "IP détectée pour l'ESP32 : $esp_ip"
        info "Test ping vers $esp_ip (3 paquets)..."
        if ping -c 3 -W 2 "$esp_ip" >/dev/null 2>&1; then
            ok "Ping vers l'ESP32 ($esp_ip) : SUCCÈS"
        else
            err "Ping vers l'ESP32 ($esp_ip) : ÉCHEC"
            warn "Vérifiez que l'ESP32 est allumé et connecté au hotspot."
        fi

        # Test de l'API HTTP si curl est disponible
        if command -v curl >/dev/null 2>&1; then
            info "Test de l'API HTTP : http://${esp_ip}/api"
            local response
            response=$(curl -s --connect-timeout 5 "http://${esp_ip}/api" 2>/dev/null)
            if [ $? -eq 0 ] && [ -n "$response" ]; then
                ok "Réponse de l'API ESP32 : ${response} °C"
            else
                err "L'API HTTP de l'ESP32 ne répond pas."
                warn "Vérifiez que l'ESP32 est bien démarré et son serveur HTTP actif."
            fi
        else
            warn "curl non installé : test HTTP ignoré (apt-get install curl)"
        fi
    else
        warn "Impossible de déterminer l'IP de l'ESP32 (aucun bail DHCP trouvé)."
        info "Assurez-vous que l'ESP32 est allumé et connecté au SSID : $SSID"
    fi

    # --- Test mDNS ---
    if command -v avahi-browse >/dev/null 2>&1; then
        info "Test mDNS : recherche de 'thermo.local'..."
        if avahi-resolve-host-name thermo.local 2>/dev/null | grep -q "thermo"; then
            ok "thermo.local est résolu par mDNS."
        else
            warn "thermo.local non résolu (l'ESP32 n'est peut-être pas encore connecté)."
        fi
    fi

    # --- 7. Ports réseau utilisés ---
    section "Ports réseau actifs (DHCP:67, DNS:53)"
    if command -v ss >/dev/null 2>&1; then
        echo "Port 67 (DHCP) :"
        ss -ulnp | grep ':67' || warn "Port 67 non trouvé (dnsmasq peut-être pas actif)"
        echo
        echo "Port 53 (DNS - désactivé normalement) :"
        ss -ulnp | grep ':53' || info "Port 53 non utilisé (normal : DNS désactivé dans dnsmasq)"
    fi

    # --- 8. Fichiers de configuration actifs ---
    section "Fichiers de configuration"
    for f in "$HOSTAPD_CONF" "$DNSMASQ_CONF"; do
        echo "--- $f ---"
        cat "$f" 2>/dev/null || warn "$f absent"
        echo
    done

    echo "--- Bloc hotspot dans $DHCPCD_CONF ---"
    sed -n "/^${DHCPCD_BEGIN_MARKER}$/,/^${DHCPCD_END_MARKER}$/p" "$DHCPCD_CONF" 2>/dev/null || \
        warn "Bloc hotspot absent de ${DHCPCD_CONF}"

    # --- 9. Diagnostics automatiques (résumé) ---
    section "Diagnostics automatiques (résumé)"

    # Service hostapd
    if systemctl is-active --quiet hostapd; then
        ok "hostapd est actif."
    else
        err "hostapd n'est pas actif. Consultez : journalctl -u hostapd -n 50"
    fi

    # Service dnsmasq
    if systemctl is-active --quiet dnsmasq; then
        ok "dnsmasq est actif."
    else
        err "dnsmasq n'est pas actif. Consultez : journalctl -u dnsmasq -n 50"
    fi

    # Service avahi-daemon
    if systemctl is-active --quiet avahi-daemon; then
        ok "avahi-daemon est actif (résolution thermo.local possible)."
    else
        warn "avahi-daemon n'est pas actif → http://thermo.local non résolu."
        warn "Lancez : sudo systemctl start avahi-daemon"
    fi

    # IP statique sur wlan0
    if ip a show "$WIFI_IFACE" 2>/dev/null | grep -q "${AP_IP}/24"; then
        ok "IP statique ${AP_IP}/24 présente sur ${WIFI_IFACE}."
    else
        err "IP statique ${AP_IP}/24 absente sur ${WIFI_IFACE}."
        err "Vérifiez dhcpcd : systemctl status dhcpcd"
    fi

    # Mode AP actif
    if iw dev "$WIFI_IFACE" info 2>/dev/null | grep -q "type AP"; then
        ok "${WIFI_IFACE} est en mode AP."
    else
        err "${WIFI_IFACE} n'est pas en mode AP."
        err "Vérifiez hostapd : journalctl -u hostapd -n 30"
    fi

    # SSID diffusé
    if iw dev "$WIFI_IFACE" info 2>/dev/null | grep -q "ssid ${SSID}"; then
        ok "SSID \"${SSID}\" est diffusé."
    else
        err "SSID \"${SSID}\" non détecté sur ${WIFI_IFACE}."
    fi

    # --- 10. Logs récents ---
    section "Logs récents (30 dernières lignes par service)"
    for service in hostapd dnsmasq avahi-daemon dhcpcd; do
        echo "--- $service ---"
        journalctl -u "$service" -n 30 --no-pager 2>/dev/null || true
        echo
    done

    section "Fin de la vérification"
    echo "Pour lancer le test Python de communication ESP32 :"
    echo "  python3 test_esp32.py"
    echo
}

# =============================================================================
# CONFIGURATION COMPLÈTE DU HOTSPOT (mode setup)
# =============================================================================
setup_hotspot() {
    section "CONFIGURATION DU HOTSPOT WIFI DU PI 5 (v2.1)"

    check_os_version     # Avertissement si Bookworm
    install_packages     # hostapd, dnsmasq, dhcpcd5, iw, avahi-daemon
    disable_conflicting_services  # Neutralise wpa_supplicant et NetworkManager
    write_hostapd_config # Point d'accès Wi-Fi
    write_dnsmasq_config # Serveur DHCP
    write_dhcpcd_config  # IP statique du Pi sur wlan0
    configure_avahi      # Résolution mDNS (thermo.local)
    enable_services      # Activation au démarrage
    restart_services     # Redémarrage ordonné
    show_setup_summary   # Récapitulatif

    echo
    echo "Prochaines étapes :"
    echo "  1. Alimentez l'ESP32 - il doit se connecter automatiquement"
    echo "  2. sudo $0 check       # Vérification complète"
    echo "  3. python3 test_esp32.py  # Test de communication"
    echo
}

# =============================================================================
# AFFICHAGE DE L'AIDE
# =============================================================================
show_help() {
    print_sep
    echo "Usage : sudo $0 {setup|check|sysinfo}"
    print_sep
    echo "  setup   : configure complètement le hotspot Wi-Fi du Pi 5"
    echo "            (installe les paquets, écrit les configs, redémarre les services)"
    echo "  check   : vérifie l'état réel de la configuration et la connectivité ESP32"
    echo "  sysinfo : affiche les informations système (OS, versions outils, matériel Wi-Fi)"
    print_sep
    echo "Prérequis : être en root (sudo)"
    echo "Projet    : My Human Kit - IMT 2025"
    print_sep
}

# =============================================================================
# POINT D'ENTRÉE PRINCIPAL
# =============================================================================
main() {
    require_root

    if [ $# -ne 1 ]; then
        show_help
        exit 1
    fi

    case "$1" in
        setup)
            setup_hotspot
            ;;
        check)
            check_hotspot
            ;;
        sysinfo)
            show_sysinfo
            ;;
        help|--help|-h)
            show_help
            ;;
        *)
            err "Mode inconnu : '$1'"
            show_help
            exit 1
            ;;
    esac
}

main "$@"
