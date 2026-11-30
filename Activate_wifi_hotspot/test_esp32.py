#!/usr/bin/env python3
# =============================================================================
# Module      : test_esp32.py
# Description : Script de test et de diagnostic de la communication entre le
#               Raspberry Pi 5 (hotspot Wi-Fi) et l'ESP32 équipé du capteur
#               DS18B20 (firmware ThermoWifi_MHK.ino).
#
#               Ce script effectue une série de tests progressifs :
#                 1. Vérification de la configuration réseau locale du Pi 5
#                 2. Détection de l'IP de l'ESP32 via les baux DHCP
#                 3. Test de ping (couche réseau)
#                 4. Test de l'API HTTP GET /api (température brute)
#                 5. Test de l'interface web GET /  (page HTML)
#                 6. Résolution mDNS (http://thermo.local)
#                 7. Test de robustesse : N requêtes successives
#
#               Chaque test est indépendant : un échec n'interrompt pas la suite.
#               Un résumé coloré est affiché en fin d'exécution.
#
# Usage :
#   python3 test_esp32.py                    # Tests avec IP auto-détectée
#   python3 test_esp32.py --ip 192.168.50.23 # Tests avec IP forcée
#   python3 test_esp32.py --host thermo.local # Tests via mDNS
#   python3 test_esp32.py --repeat 10        # 10 requêtes de robustesse
#   python3 test_esp32.py --help
#
# Dépendances Python :
#   - Bibliothèques standard uniquement (urllib, subprocess, socket, argparse)
#   - Aucune installation pip requise
#
# Compatibilité :
#   - Python 3.7+  (Raspberry Pi OS Bullseye et Bookworm)
#   - Linux uniquement (utilise les commandes système ping, ip, cat)
#
# Projet : My Human Kit - IMT 2025
# =============================================================================
__version__ = "1.0"
__date__    = "2026-04-27"

import argparse
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Optional

# =============================================================================
# CONSTANTES DE CONFIGURATION
# Ces valeurs doivent correspondre au script bash et au firmware ESP32
# =============================================================================

# Adresse IP du Pi 5 sur le réseau hotspot (AP_IP dans le script bash)
PI_IP: str = "192.168.50.1"

# Plage IP des clients DHCP (DHCP_START / DHCP_END dans le script bash)
DHCP_RANGE_START: str = "192.168.50.10"
DHCP_RANGE_END:   str = "192.168.50.100"

# Nom mDNS de l'ESP32 (hostname dans ThermoWifi_MHK.ino)
ESP32_MDNS_HOST: str = "thermo.local"

# Port HTTP de l'ESP32 (WebServer server(80) dans le firmware)
ESP32_HTTP_PORT: int = 80

# Valeur d'erreur capteur renvoyée par l'ESP32 (DEVICE_DISCONNECTED_C)
ESP32_SENSOR_ERROR_VALUE: float = -999.0

# Timeout HTTP par défaut (secondes)
HTTP_TIMEOUT: int = 5

# Fichiers de baux DHCP potentiels (varie selon la distribution)
DHCP_LEASE_FILES: list = [
    "/var/lib/misc/dnsmasq.leases",
    "/tmp/dnsmasq.leases",
    "/var/lib/dnsmasq/dnsmasq.leases",
]

# Interface Wi-Fi du Pi (WIFI_IFACE dans le script bash)
WIFI_IFACE: str = "wlan0"

# =============================================================================
# CODES COULEUR ANSI POUR L'AFFICHAGE EN TERMINAL
# =============================================================================
COLOR_GREEN:  str = "\033[92m"
COLOR_RED:    str = "\033[91m"
COLOR_YELLOW: str = "\033[93m"
COLOR_CYAN:   str = "\033[96m"
COLOR_RESET:  str = "\033[0m"
COLOR_BOLD:   str = "\033[1m"


def c_ok(msg: str) -> str:
    """Formate un message succès en vert."""
    return f"{COLOR_GREEN}[OK]   {msg}{COLOR_RESET}"


def c_err(msg: str) -> str:
    """Formate un message d'erreur en rouge."""
    return f"{COLOR_RED}[FAIL] {msg}{COLOR_RESET}"


def c_warn(msg: str) -> str:
    """Formate un avertissement en jaune."""
    return f"{COLOR_YELLOW}[WARN] {msg}{COLOR_RESET}"


def c_info(msg: str) -> str:
    """Formate un message informatif en cyan."""
    return f"{COLOR_CYAN}[INFO] {msg}{COLOR_RESET}"


def c_section(title: str) -> None:
    """Affiche un titre de section en gras."""
    print()
    print(f"{COLOR_BOLD}{'=' * 60}{COLOR_RESET}")
    print(f"{COLOR_BOLD}  {title}{COLOR_RESET}")
    print(f"{COLOR_BOLD}{'=' * 60}{COLOR_RESET}")


# =============================================================================
# CLASSE DE RÉSULTATS
# Collecte les résultats de chaque test pour le résumé final
# =============================================================================

class TestResult:
    """
    Stocke le résultat d'un test individuel.

    Parameters
    ----------
    name : str
        Nom court du test.
    passed : bool
        True si le test a réussi.
    detail : str
        Message détaillé (valeur mesurée, erreur, etc.).
    """

    def __init__(self, name: str, passed: bool, detail: str = "") -> None:
        self.name   = name
        self.passed = passed
        self.detail = detail


# Accumulateur global des résultats
results: list[TestResult] = []


def record(name: str, passed: bool, detail: str = "") -> bool:
    """
    Enregistre un résultat de test et l'affiche immédiatement.

    Parameters
    ----------
    name : str
        Identifiant court du test.
    passed : bool
        True = succès, False = échec.
    detail : str, optional
        Informations complémentaires affichées avec le résultat.

    Returns
    -------
    bool
        La valeur de ``passed`` (pratique pour les conditions en ligne).
    """
    results.append(TestResult(name, passed, detail))
    if passed:
        print(c_ok(f"{name} : {detail}"))
    else:
        print(c_err(f"{name} : {detail}"))
    return passed


# =============================================================================
# TEST 1 : CONFIGURATION RÉSEAU LOCALE DU PI 5
# =============================================================================

def test_local_network() -> None:
    """
    Vérifie que le Pi 5 est correctement configuré en tant que hotspot.

    Contrôles effectués :
    - Présence de l'interface wlan0
    - IP 192.168.50.1/24 assignée à wlan0
    - Mode AP actif (via iw)
    - SSID "RPI-HOTSPOT" diffusé
    """
    c_section("TEST 1 : Configuration réseau locale du Pi 5")

    # --- Présence de l'interface wlan0 ---
    result = subprocess.run(
        ["ip", "a", "show", WIFI_IFACE],
        capture_output=True, text=True
    )
    iface_ok = result.returncode == 0
    record(
        "Interface wlan0",
        iface_ok,
        "présente" if iface_ok else f"absente ou erreur : {result.stderr.strip()}"
    )

    if not iface_ok:
        print(c_warn("Impossible de continuer les tests réseau sans wlan0."))
        return

    # --- IP statique 192.168.50.1 ---
    ip_ok = PI_IP in result.stdout
    record(
        "IP statique Pi",
        ip_ok,
        f"{PI_IP} trouvée sur {WIFI_IFACE}" if ip_ok
        else f"{PI_IP} absente de {WIFI_IFACE} - vérifiez dhcpcd"
    )

    # --- Mode AP (hostapd) ---
    iw_result = subprocess.run(
        ["iw", "dev", WIFI_IFACE, "info"],
        capture_output=True, text=True
    )
    ap_ok = "type AP" in iw_result.stdout
    record(
        "Mode AP (hostapd)",
        ap_ok,
        "wlan0 en mode AP" if ap_ok
        else "wlan0 n'est pas en mode AP - vérifiez hostapd"
    )

    # --- SSID diffusé ---
    ssid_ok = "ssid RPI-HOTSPOT" in iw_result.stdout
    record(
        "SSID RPI-HOTSPOT",
        ssid_ok,
        "SSID diffusé" if ssid_ok else "SSID non détecté"
    )

    # --- Etat des services ---
    print()
    print(c_info("État des services systemd :"))
    for svc in ["hostapd", "dnsmasq", "avahi-daemon"]:
        r = subprocess.run(
            ["systemctl", "is-active", svc],
            capture_output=True, text=True
        )
        status = r.stdout.strip()
        is_active = status == "active"
        record(
            f"Service {svc}",
            is_active,
            status
        )


# =============================================================================
# TEST 2 : DÉTECTION DE L'IP DE L'ESP32
# =============================================================================

def get_esp32_ip_from_dhcp() -> Optional[str]:
    """
    Recherche l'adresse IP de l'ESP32 dans les fichiers de baux DHCP dnsmasq.

    Cherche un bail correspondant à un hostname contenant "thermo" ou "esp",
    ou à défaut retourne la première IP de la plage DHCP trouvée dans les baux.

    Returns
    -------
    Optional[str]
        Adresse IP de l'ESP32, ou None si introuvable.
    """
    for lease_path in DHCP_LEASE_FILES:
        p = Path(lease_path)
        if not p.exists():
            continue

        print(c_info(f"Fichier de baux trouvé : {lease_path}"))
        content = p.read_text()

        if not content.strip():
            print(c_warn("Fichier de baux vide : aucun client connecté."))
            return None

        first_ip = None
        for line in content.splitlines():
            # Format dnsmasq : <expiration> <MAC> <IP> <hostname> <identifiant>
            parts = line.split()
            if len(parts) >= 4:
                ip       = parts[2]
                hostname = parts[3].lower()

                # Mémoriser la première IP valide de la plage DHCP
                if first_ip is None:
                    first_ip = ip

                # Priorité aux hostnames contenant "thermo" ou "esp"
                if "thermo" in hostname or "esp" in hostname:
                    print(c_info(f"Client identifié comme ESP32 : {hostname} → {ip}"))
                    return ip

        # Aucun match par hostname, on retourne la première IP trouvée
        if first_ip:
            print(c_warn(f"Aucun client 'thermo'/'esp' trouvé - utilisation de : {first_ip}"))
            return first_ip

    return None


def test_esp32_detection(forced_ip: Optional[str] = None) -> Optional[str]:
    """
    Détecte ou valide l'adresse IP de l'ESP32.

    Parameters
    ----------
    forced_ip : Optional[str]
        Si fournie, utilise cette IP sans chercher dans les baux DHCP.

    Returns
    -------
    Optional[str]
        IP de l'ESP32 à utiliser pour les tests suivants, ou None.
    """
    c_section("TEST 2 : Détection de l'ESP32")

    if forced_ip:
        print(c_info(f"IP forcée par l'utilisateur : {forced_ip}"))
        record("IP ESP32 (forcée)", True, forced_ip)
        return forced_ip

    esp_ip = get_esp32_ip_from_dhcp()

    if esp_ip:
        record("IP ESP32 (baux DHCP)", True, esp_ip)
        return esp_ip
    else:
        record(
            "IP ESP32 (baux DHCP)",
            False,
            "Aucun bail DHCP trouvé. L'ESP32 est-il allumé et connecté au SSID RPI-HOTSPOT ?"
        )
        print(c_warn("Conseil : vérifiez les logs dnsmasq :"))
        print(c_warn("  sudo journalctl -u dnsmasq -n 30"))
        return None


# =============================================================================
# TEST 3 : PING VERS L'ESP32
# =============================================================================

def test_ping(esp_ip: str) -> bool:
    """
    Envoie 3 paquets ICMP vers l'ESP32 pour vérifier la connectivité réseau.

    Parameters
    ----------
    esp_ip : str
        Adresse IP de l'ESP32.

    Returns
    -------
    bool
        True si au moins un paquet reçu, False sinon.
    """
    c_section(f"TEST 3 : Connectivité réseau (ping {esp_ip})")

    result = subprocess.run(
        ["ping", "-c", "3", "-W", "2", esp_ip],
        capture_output=True, text=True
    )

    success = result.returncode == 0

    # Extraction du résumé de ping (dernière ligne significative)
    summary_lines = [l for l in result.stdout.splitlines() if "packet" in l or "ms" in l]
    summary = " | ".join(summary_lines) if summary_lines else result.stdout.strip()

    record(
        f"Ping vers {esp_ip}",
        success,
        summary if success else f"Échec (code {result.returncode}) - {result.stderr.strip()}"
    )

    if not success:
        print(c_warn("Conseil : vérifiez que l'ESP32 est bien alimenté et connecté."))
        print(c_warn("  iw dev wlan0 station dump   # Voir les clients connectés"))

    return success


# =============================================================================
# TEST 4 : API HTTP GET /api (VALEUR DE TEMPÉRATURE BRUTE)
# =============================================================================

def test_api_temperature(host: str) -> Optional[float]:
    """
    Interroge l'API HTTP de l'ESP32 sur la route GET /api.

    L'ESP32 répond avec la valeur de température en texte brut (ex: "22.5").
    Une valeur de -999.0 indique une erreur du capteur DS18B20.

    Parameters
    ----------
    host : str
        Adresse IP ou nom d'hôte de l'ESP32 (ex: "192.168.50.23" ou "thermo.local").

    Returns
    -------
    Optional[float]
        Valeur de température en °C, ou None en cas d'erreur HTTP.
    """
    c_section(f"TEST 4 : API température HTTP GET http://{host}/api")

    url = f"http://{host}/api"
    print(c_info(f"Requête : {url}"))

    try:
        req = urllib.request.urlopen(url, timeout=HTTP_TIMEOUT)
        body = req.read().decode("utf-8").strip()
        code = req.getcode()

        print(c_info(f"HTTP {code} - Réponse brute : '{body}'"))

        # Conversion en float
        temp = float(body)

        # Vérification de la valeur renvoyée par l'ESP32
        if temp == ESP32_SENSOR_ERROR_VALUE:
            record(
                "API /api",
                False,
                f"Capteur DS18B20 en erreur (valeur {temp}). Vérifiez le câblage GPIO 4."
            )
            return None
        elif temp < -50.0 or temp > 100.0:
            record(
                "API /api",
                False,
                f"Valeur hors plage physique : {temp} °C (plage attendue : -50 à +100)"
            )
            return temp
        else:
            record("API /api", True, f"Température mesurée : {temp:.1f} °C")
            return temp

    except urllib.error.URLError as exc:
        record("API /api", False, f"Erreur réseau : {exc.reason}")
    except urllib.error.HTTPError as exc:
        record("API /api", False, f"Erreur HTTP {exc.code} : {exc.reason}")
    except ValueError as exc:
        record("API /api", False, f"Réponse non numérique reçue : {exc}")
    except TimeoutError:
        record("API /api", False, f"Timeout après {HTTP_TIMEOUT}s")

    return None


# =============================================================================
# TEST 5 : INTERFACE WEB GET / (PAGE HTML)
# =============================================================================

def test_web_interface(host: str) -> None:
    """
    Vérifie que l'interface web HTML de l'ESP32 répond correctement.

    Contrôles :
    - Code HTTP 200
    - Présence du tag <title> dans la page
    - Présence du mot "Thermomètre" ou "Machine à Lire"

    Parameters
    ----------
    host : str
        Adresse IP ou nom d'hôte de l'ESP32.
    """
    c_section(f"TEST 5 : Interface web HTML GET http://{host}/")

    url = f"http://{host}/"
    print(c_info(f"Requête : {url}"))

    try:
        req = urllib.request.urlopen(url, timeout=HTTP_TIMEOUT)
        body = req.read().decode("utf-8")
        code = req.getcode()

        html_ok     = "<html" in body.lower()
        title_ok    = "<title>" in body.lower()
        content_ok  = "thermomètre" in body.lower() or "machine" in body.lower()
        refresh_ok  = "http-equiv='refresh'" in body or 'http-equiv="refresh"' in body

        record("Web / HTTP 200",       code == 200,  f"Code : {code}")
        record("Web / HTML valide",    html_ok,       "balise <html> présente")
        record("Web / Titre présent",  title_ok,      "<title> trouvée")
        record("Web / Contenu correct",content_ok,    "Contenu attendu trouvé")
        record("Web / Auto-refresh 5s",refresh_ok,    "meta refresh présente" if refresh_ok
                                                       else "meta refresh absente")

        print(c_info(f"Taille de la page HTML : {len(body)} octets"))

    except urllib.error.URLError as exc:
        record("Web /", False, f"Erreur réseau : {exc.reason}")
    except TimeoutError:
        record("Web /", False, f"Timeout après {HTTP_TIMEOUT}s")


# =============================================================================
# TEST 6 : RÉSOLUTION mDNS (thermo.local)
# =============================================================================

def test_mdns() -> Optional[str]:
    """
    Tente de résoudre le nom mDNS "thermo.local" en adresse IP.

    Cette résolution nécessite qu'avahi-daemon soit actif sur le Pi 5
    et que l'ESP32 soit connecté et ait annoncé son nom via mDNS.

    Returns
    -------
    Optional[str]
        IP résolue pour thermo.local, ou None si la résolution échoue.
    """
    c_section("TEST 6 : Résolution mDNS (thermo.local)")

    try:
        # Résolution DNS/mDNS standard via le système
        ip = socket.getaddrinfo(ESP32_MDNS_HOST, None)[0][4][0]
        record(
            "mDNS thermo.local",
            True,
            f"Résolu → {ip}"
        )
        return ip
    except socket.gaierror as exc:
        record(
            "mDNS thermo.local",
            False,
            f"Non résolu : {exc}. Vérifiez avahi-daemon : sudo systemctl status avahi-daemon"
        )
        return None


# =============================================================================
# TEST 7 : ROBUSTESSE - N REQUÊTES SUCCESSIVES
# =============================================================================

def test_robustness(host: str, n_requests: int = 5) -> None:
    """
    Envoie N requêtes successives à l'API /api et mesure la fiabilité.

    Calcule :
    - Taux de succès (%)
    - Temps de réponse min / max / moyen
    - Écart de température min / max sur la série

    Parameters
    ----------
    host : str
        Adresse IP ou nom d'hôte de l'ESP32.
    n_requests : int
        Nombre de requêtes à effectuer (défaut : 5).
    """
    c_section(f"TEST 7 : Robustesse ({n_requests} requêtes successives vers http://{host}/api)")

    url       = f"http://{host}/api"
    successes = 0
    temps_c   : list[float] = []
    durations : list[float] = []

    for i in range(1, n_requests + 1):
        t_start = time.monotonic()
        try:
            req      = urllib.request.urlopen(url, timeout=HTTP_TIMEOUT)
            body     = req.read().decode("utf-8").strip()
            duration = time.monotonic() - t_start
            temp     = float(body)

            # On ne comptabilise pas les erreurs capteur dans les stats
            if temp != ESP32_SENSOR_ERROR_VALUE:
                successes += 1
                temps_c.append(temp)
                durations.append(duration)
                print(f"  Requête {i:2d}/{n_requests} : {temp:.1f} °C  ({duration*1000:.0f} ms) ✓")
            else:
                print(c_warn(f"  Requête {i:2d}/{n_requests} : erreur capteur DS18B20"))

        except Exception as exc:
            duration = time.monotonic() - t_start
            print(c_err(f"  Requête {i:2d}/{n_requests} : ÉCHEC ({duration*1000:.0f} ms) - {exc}"))

        # Petite pause entre les requêtes pour ne pas saturer l'ESP32
        time.sleep(0.5)

    # --- Résumé statistique ---
    print()
    success_rate = (successes / n_requests) * 100
    record(
        "Robustesse",
        successes == n_requests,
        f"{successes}/{n_requests} réussies ({success_rate:.0f}%)"
    )

    if durations:
        avg_ms  = sum(durations) / len(durations) * 1000
        min_ms  = min(durations) * 1000
        max_ms  = max(durations) * 1000
        print(c_info(f"Temps de réponse : min={min_ms:.0f}ms  moy={avg_ms:.0f}ms  max={max_ms:.0f}ms"))

    if temps_c:
        print(c_info(f"Température : min={min(temps_c):.1f}°C  max={max(temps_c):.1f}°C"))


# =============================================================================
# RÉSUMÉ FINAL
# =============================================================================

def print_summary() -> None:
    """
    Affiche le résumé coloré de tous les tests effectués.
    Indique le nombre de tests réussis / échoués et le statut global.
    """
    c_section("RÉSUMÉ FINAL DES TESTS")

    passed_count = sum(1 for r in results if r.passed)
    failed_count = len(results) - passed_count

    for r in results:
        if r.passed:
            print(f"  {COLOR_GREEN}✓{COLOR_RESET}  {r.name:<35} {r.detail}")
        else:
            print(f"  {COLOR_RED}✗{COLOR_RESET}  {r.name:<35} {r.detail}")

    print()
    print(f"{COLOR_BOLD}Total : {passed_count} réussis / {failed_count} échoués "
          f"sur {len(results)} tests{COLOR_RESET}")

    if failed_count == 0:
        print(f"{COLOR_GREEN}{COLOR_BOLD}✓ Tous les tests sont passés. "
              f"La chaîne Pi 5 → ESP32 fonctionne correctement.{COLOR_RESET}")
    elif passed_count == 0:
        print(f"{COLOR_RED}{COLOR_BOLD}✗ Aucun test n'a réussi. "
              f"Vérifiez la configuration complète.{COLOR_RESET}")
    else:
        print(f"{COLOR_YELLOW}{COLOR_BOLD}⚠ Certains tests ont échoué. "
              f"Consultez les messages ci-dessus pour le diagnostic.{COLOR_RESET}")

    print()
    print("Commandes de diagnostic utiles :")
    print("  sudo ./PI_5_Wifi_Hot_Spot_configuration.sh check")
    print("  sudo journalctl -u hostapd -n 30")
    print("  sudo journalctl -u dnsmasq -n 30")
    print("  iw dev wlan0 station dump")
    print()


# =============================================================================
# POINT D'ENTRÉE PRINCIPAL
# =============================================================================

def main() -> None:
    """
    Point d'entrée principal du script de test.

    Parse les arguments de la ligne de commande, exécute les tests
    dans l'ordre et affiche le résumé final.
    """
    parser = argparse.ArgumentParser(
        description=(
            f"test_esp32.py v{__version__} - Diagnostic de communication "
            "Raspberry Pi 5 ↔ ESP32 DS18B20\n"
            "Projet My Human Kit - IMT 2025"
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Exemples :\n"
            "  python3 test_esp32.py                    # Détection auto de l'IP ESP32\n"
            "  python3 test_esp32.py --ip 192.168.50.23 # IP forcée\n"
            "  python3 test_esp32.py --host thermo.local # Via mDNS\n"
            "  python3 test_esp32.py --repeat 10        # 10 requêtes de robustesse\n"
            "  python3 test_esp32.py --no-ping          # Sauter le test ping\n"
        )
    )

    parser.add_argument(
        "--ip",
        metavar="ADRESSE_IP",
        default=None,
        help="Forcer l'adresse IP de l'ESP32 (ex: 192.168.50.23). "
             "Par défaut : détection via les baux DHCP."
    )
    parser.add_argument(
        "--host",
        metavar="HOSTNAME",
        default=None,
        help="Nom d'hôte à utiliser pour les tests HTTP (ex: thermo.local). "
             "Surpasse --ip pour les tests HTTP uniquement."
    )
    parser.add_argument(
        "--repeat",
        metavar="N",
        type=int,
        default=5,
        help="Nombre de requêtes pour le test de robustesse (défaut: 5)."
    )
    parser.add_argument(
        "--no-ping",
        action="store_true",
        help="Sauter le test ping (utile si ICMP est bloqué)."
    )
    parser.add_argument(
        "--version",
        action="version",
        version=f"%(prog)s {__version__} ({__date__})"
    )

    args = parser.parse_args()

    # --- En-tête ---
    print()
    print(f"{COLOR_BOLD}{'=' * 60}{COLOR_RESET}")
    print(f"{COLOR_BOLD}  test_esp32.py v{__version__} - {__date__}{COLOR_RESET}")
    print(f"{COLOR_BOLD}  Diagnostic Pi 5 (hotspot) ↔ ESP32 (DS18B20){COLOR_RESET}")
    print(f"{COLOR_BOLD}{'=' * 60}{COLOR_RESET}")

    # TEST 1 : Configuration réseau locale du Pi 5
    test_local_network()

    # TEST 2 : Détection de l'IP de l'ESP32
    esp_ip = test_esp32_detection(forced_ip=args.ip)

    # Détermination du host HTTP à utiliser
    http_host = args.host if args.host else esp_ip

    if esp_ip is None and http_host is None:
        print()
        print(c_err("Impossible de continuer sans adresse IP de l'ESP32."))
        print(c_warn("Conseil : utilisez --ip pour forcer l'IP ou --host thermo.local"))
        print_summary()
        sys.exit(1)

    # TEST 3 : Ping
    if not args.no_ping and esp_ip:
        ping_ok = test_ping(esp_ip)
        if not ping_ok:
            print(c_warn("Le ping a échoué mais les tests HTTP vont quand même être tentés."))
    elif args.no_ping:
        print(c_info("Test ping ignoré (--no-ping)."))

    # TEST 4 : API HTTP /api
    if http_host:
        temperature = test_api_temperature(http_host)

        if temperature is not None:
            print()
            print(f"{COLOR_BOLD}>>> Température actuelle : {temperature:.1f} °C <<<{COLOR_RESET}")
    else:
        print(c_warn("Test API ignoré : aucun host HTTP disponible."))

    # TEST 5 : Interface web /
    if http_host:
        test_web_interface(http_host)

    # TEST 6 : Résolution mDNS (toujours tenté, quel que soit le mode)
    test_mdns()

    # TEST 7 : Robustesse
    if http_host:
        test_robustness(http_host, n_requests=args.repeat)

    # RÉSUMÉ FINAL
    print_summary()

    # Code de sortie : 0 si tous les tests réussis, 1 sinon
    failed = sum(1 for r in results if not r.passed)
    sys.exit(0 if failed == 0 else 1)


if __name__ == "__main__":
    main()
