#!/usr/bin/env bash
__version__="2026.4.1"
__date__="2026-12-01"
# =============================================================================
# Module      : hotspot_station_watchdog.sh
# Description : Surveillance des appareils connectés au hotspot Wi-Fi du
#               Raspberry Pi 5 (RPI-HOTSPOT, interface wlan0) et suppression
#               automatique des associations « fantômes ».
#
# Projet      : Read For Me - machine à lire multifonction open source
#
# -----------------------------------------------------------------------------
# POURQUOI CE SCRIPT EXISTE (diagnostic du 01/12/2026)
# -----------------------------------------------------------------------------
#   La puce Wi-Fi du Raspberry Pi 5 (pilote brcmfmac) gère elle-même la table
#   des appareils associés au point d'accès. Quand un appareil disparaît sans
#   se déconnecter proprement (reset, coupure d'alimentation ou flashage de
#   l'ESP32 du thermomètre), la puce GARDE son ancienne association : c'est
#   une entrée « fantôme ».
#
#   Quand l'appareil revient avec la même adresse MAC :
#     1. la puce ignore ses demandes d'authentification (côté ESP32 :
#        suite de « raison 2 : AUTH_EXPIRE ») ;
#     2. hostapd n'en est jamais informé (journal hostapd vide) ;
#     3. ces demandes répétées maintiennent l'entrée « active »
#        (« inactive time: 1000 ms » dans `iw dev wlan0 station dump`),
#        elle n'expire donc jamais ;
#     4. l'appareil ne peut plus se reconnecter tant que hostapd n'est pas
#        redémarré ou que l'entrée n'est pas supprimée à la main.
#
#   Constat : « connected time: 8037 seconds » pour l'ESP32 alors qu'il avait
#   été redémarré plusieurs fois. Preuve : la commande
#       sudo iw dev wlan0 station del 88:13:bf:6a:9f:1c
#   a provoqué la reconnexion immédiate de l'ESP32 (association, échange de
#   clés WPA2, adresse IP, annonce vocale de la machine à lire).
#
#   L'ESP32 ne peut PAS corriger cela seul : n'étant jamais réellement
#   associé, il ne peut pas envoyer de désauthentification (essai du
#   firmware ThermoWifi 2026.4.1, échec documenté). Le déblocage doit donc
#   venir du Pi : c'est le rôle de ce script.
#
# -----------------------------------------------------------------------------
# PRINCIPE
# -----------------------------------------------------------------------------
#   Toutes les CHECK_INTERVAL secondes, pour chaque appareil listé par
#   `iw dev wlan0 station dump` :
#     1. on cherche son adresse IP dans les baux DHCP de dnsmasq ;
#     2. on vérifie qu'il répond à une requête ARP sur wlan0 (couche réseau
#        la plus basique : tout appareil réellement connecté y répond, même
#        un PC Windows dont le pare-feu bloque le ping) ;
#     3. sans adresse IP connue ou sans réponse ARP, on compte un « échec » ;
#        une réponse remet le compteur à zéro ;
#     4. après MAX_MISSES échecs CONSÉCUTIFS (3 × 20 s = 1 min par défaut),
#        l'entrée est supprimée avec `iw dev wlan0 station del <MAC>`.
#
#   Sans risque pour un appareil sain : s'il était retiré à tort, il se
#   reconnecterait seul en quelques secondes. Un appareil qui vient de
#   s'associer et attend son adresse DHCP n'est pas touché : il lui faudrait
#   rester une minute entière sans adresse IP.
#
# -----------------------------------------------------------------------------
# UTILISATION
# -----------------------------------------------------------------------------
#   En service (normal) : lancé par systemd/hotspot-watchdog.service.
#   À la main, pour un essai sans rien supprimer :
#       sudo ./hotspot_station_watchdog.sh --dry-run
#   Aide :
#       ./hotspot_station_watchdog.sh --help
#
#   Réglages (variables d'environnement, valeurs par défaut entre crochets) :
#       WIFI_IFACE      interface du point d'accès            [wlan0]
#       CHECK_INTERVAL  secondes entre deux contrôles         [20]
#       MAX_MISSES      échecs consécutifs avant suppression  [3]
#
#   Journal : sudo journalctl -u hotspot-watchdog -f
#
# Dépendances : bash ≥ 4 (tableaux associatifs), iw, iproute2 (ip), iputils
#               (ping) ; arping utilisé s'il est installé (optionnel).
# Droits      : root (iw station del et ip neigh del l'exigent).
# =============================================================================

set -u   # Erreur si une variable non définie est utilisée (évite les fautes de frappe)

# -----------------------------------------------------------------------------
# Réglages (modifiables par variables d'environnement, voir l'en-tête)
# -----------------------------------------------------------------------------
WIFI_IFACE="${WIFI_IFACE:-wlan0}"         # Interface du hotspot
CHECK_INTERVAL="${CHECK_INTERVAL:-20}"    # Période des contrôles (s)
MAX_MISSES="${MAX_MISSES:-3}"             # Échecs consécutifs avant suppression

# Emplacements possibles du fichier de baux de dnsmasq (le premier trouvé
# est utilisé ; même liste que PI_5_Wifi_Hot_Spot_configuration.sh)
LEASE_FILES=(
    /var/lib/misc/dnsmasq.leases
    /var/lib/dnsmasq/dnsmasq.leases
    /tmp/dnsmasq.leases
)

DRY_RUN=0   # 1 = journaliser seulement, ne rien supprimer (option --dry-run)

# Compteur d'échecs consécutifs par adresse MAC (tableau associatif)
declare -A MISSES=()

# -----------------------------------------------------------------------------
# Fonctions
# -----------------------------------------------------------------------------

#######################################
# Écrit un message horodaté sur la sortie standard.
# Sous systemd, la sortie standard va dans le journal (journalctl).
# Arguments:
#   $* : texte du message
# Outputs:
#   Une ligne « [watchdog] message » sur stdout
#######################################
log() {
    echo "[watchdog] $*"
}

#######################################
# Affiche l'aide (en-tête du script jusqu'au premier bloc de code).
# Outputs:
#   Texte d'aide sur stdout
#######################################
usage() {
    sed -n '5,79p' "$0" | sed 's/^# \{0,1\}//'
}

#######################################
# Liste les adresses MAC des appareils associés au point d'accès.
# Globals:
#   WIFI_IFACE
# Outputs:
#   Une adresse MAC par ligne (minuscules), rien si aucun appareil
#######################################
list_stations() {
    # Lignes de la forme « Station 88:13:bf:6a:9f:1c (on wlan0) »
    iw dev "$WIFI_IFACE" station dump 2>/dev/null \
        | awk '/^Station/ {print tolower($2)}'
}

#######################################
# Retrouve l'adresse IP attribuée par dnsmasq à une adresse MAC.
# Format d'une ligne de bail : « expiration MAC IP nom identifiant ».
# Globals:
#   LEASE_FILES
# Arguments:
#   $1 : adresse MAC (minuscules)
# Outputs:
#   L'adresse IP, ou rien si aucun bail n'est trouvé
#######################################
lease_ip_for_mac() {
    local mac="$1" f
    for f in "${LEASE_FILES[@]}"; do
        if [[ -r "$f" ]]; then
            awk -v m="$mac" 'tolower($2) == m {print $3; exit}' "$f"
            return
        fi
    done
}

#######################################
# Teste si une adresse IP répond à une requête ARP sur l'interface du hotspot.
#
# Méthode 1 (si arping est installé) : requête ARP directe.
# Méthode 2 (par défaut, sans dépendance) :
#   a. on efface l'entrée du cache ARP du noyau pour cette IP, afin de ne
#      pas se fier à une ancienne réponse ;
#   b. un ping (même s'il est bloqué par un pare-feu) oblige le noyau à
#      envoyer une requête ARP ;
#   c. si l'appareil a répondu à l'ARP, le cache contient son adresse MAC
#      (états REACHABLE, STALE, DELAY ou PROBE avec « lladdr »).
#
# Globals:
#   WIFI_IFACE
# Arguments:
#   $1 : adresse IP à tester
#   $2 : adresse MAC attendue (minuscules)
# Returns:
#   0 si l'appareil répond, 1 sinon
#######################################
answers_arp() {
    local ip="$1" mac="$2"

    if command -v arping >/dev/null 2>&1; then
        arping -q -c 2 -w 3 -I "$WIFI_IFACE" "$ip" >/dev/null 2>&1
        return $?
    fi

    ip neigh del "$ip" dev "$WIFI_IFACE" >/dev/null 2>&1   # a. oubli de l'ancienne réponse
    ping -c 1 -W 2 -I "$WIFI_IFACE" "$ip" >/dev/null 2>&1   # b. déclenche une requête ARP
    # c. l'adresse MAC apprise doit être celle de l'appareil testé
    ip neigh show "$ip" dev "$WIFI_IFACE" 2>/dev/null \
        | grep -qi "lladdr ${mac}"
}

#######################################
# Supprime l'association d'un appareil (ou la journalise en mode --dry-run).
# Globals:
#   WIFI_IFACE, DRY_RUN
# Arguments:
#   $1 : adresse MAC
#   $2 : raison (texte pour le journal)
#######################################
remove_station() {
    local mac="$1" reason="$2"
    if (( DRY_RUN )); then
        log "[DRY-RUN] suppression qui serait faite : ${mac} (${reason})"
        return
    fi
    if iw dev "$WIFI_IFACE" station del "$mac" 2>/dev/null; then
        log "Association fantome supprimee : ${mac} (${reason})"
    else
        log "ECHEC de la suppression de ${mac} (deja partie ?)"
    fi
}

#######################################
# Un cycle de contrôle de tous les appareils associés.
# Globals:
#   MISSES (lu et modifié), MAX_MISSES
#######################################
check_all_stations() {
    local mac ip reason
    local -A present=()

    for mac in $(list_stations); do
        present["$mac"]=1
        ip="$(lease_ip_for_mac "$mac")"

        if [[ -n "$ip" ]] && answers_arp "$ip" "$mac"; then
            # Appareil sain : on remet son compteur à zéro (avec un message
            # seulement s'il avait eu des échecs, pour ne pas encombrer le journal)
            if (( ${MISSES[$mac]:-0} > 0 )); then
                log "${mac} (${ip}) repond de nouveau"
            fi
            MISSES["$mac"]=0
            continue
        fi

        # Échec : pas de bail DHCP, ou pas de réponse ARP
        if [[ -z "$ip" ]]; then
            reason="aucune adresse IP attribuee"
        else
            reason="pas de reponse ARP sur ${ip}"
        fi
        MISSES["$mac"]=$(( ${MISSES[$mac]:-0} + 1 ))
        log "${mac} : ${reason} (${MISSES[$mac]}/${MAX_MISSES})"

        if (( MISSES[$mac] >= MAX_MISSES )); then
            remove_station "$mac" "$reason"
            MISSES["$mac"]=0
        fi
    done

    # Oubli des compteurs des appareils qui ne sont plus associés
    for mac in "${!MISSES[@]}"; do
        [[ -n "${present[$mac]:-}" ]] || unset 'MISSES[$mac]'
    done
}

# -----------------------------------------------------------------------------
# Programme principal
# -----------------------------------------------------------------------------
case "${1:-}" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    "")        ;;
    *)         echo "Option inconnue : $1 (voir --help)" >&2; exit 2 ;;
esac

if (( EUID != 0 )); then
    echo "Ce script doit etre lance en root (sudo)." >&2
    exit 1
fi

log "Demarrage v${__version__} : interface ${WIFI_IFACE}, controle toutes les" \
    "${CHECK_INTERVAL} s, suppression apres ${MAX_MISSES} echecs consecutifs" \
    "$( (( DRY_RUN )) && echo '[MODE DRY-RUN : aucune suppression]')"

# Arrêt propre sur demande de systemd (SIGTERM) ou Ctrl+C (SIGINT)
trap 'log "Arret demande."; exit 0' TERM INT

while true; do
    check_all_stations
    sleep "$CHECK_INTERVAL" &
    wait $!   # « wait » permet de réagir immédiatement à SIGTERM pendant la pause
done
