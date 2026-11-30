#!/usr/bin/env python3
"""
=============================================================================
diagnose_wifi_esp32.py
=============================================================================

Script de diagnostic WiFi et test de connexion au thermometre ESP32.

Role :
------
Ce script realise deux types d'analyse sur le Raspberry Pi 5 :

1. DIAGNOSTIC RESEAU HOTSPOT (RPI-HOTSPOT / wlan0)
   - Etat de l'interface wlan0
   - Configuration du hotspot via nmcli
   - Regles de pare-feu nftables actives
   - Processus dnsmasq (serveur DHCP)
   - Baux DHCP attribues aux clients
   - Clients WiFi associes (iw station dump)
   - Logs NetworkManager recents

2. TEST DE CONNEXION ESP32
   - Resolution DNS de thermo.local (mDNS via Avahi)
   - Ping vers l'adresse resolue
   - Requete HTTP GET sur http://thermo.local/api
   - Affichage de la temperature mesuree

Usage :
-------
    python3 diagnose_wifi_esp32.py [--url URL] [--timeout SEC] [--repeat N]

Exemples :
----------
    # Diagnostic complet avec URL par defaut
    python3 diagnose_wifi_esp32.py

    # Tester une IP directe (si mDNS ne fonctionne pas)
    python3 diagnose_wifi_esp32.py --url http://192.168.50.x/api

    # Repeter le test HTTP 10 fois (surveillance)
    python3 diagnose_wifi_esp32.py --repeat 10

Projet  : ReadForMe -- Thermometre WiFi
Auteurs : IMT 2025
Version : 1.0.0
Date    : 2026-04-15
=============================================================================
"""

import argparse
import subprocess
import socket
import time
import sys
import os
from datetime import datetime

# Optionnel -- requests peut ne pas etre installe
try:
    import requests
    HAS_REQUESTS = True
except ImportError:
    HAS_REQUESTS = False

# =============================================================================
# CONFIGURATION PAR DEFAUT
# =============================================================================

DEFAULT_URL        = "http://thermo.local/api"
DEFAULT_TIMEOUT    = 5       # secondes
DEFAULT_REPEAT     = 1       # nombre de tentatives HTTP
DEFAULT_IFACE      = "wlan0"
DEFAULT_CON_NAME   = "readforme-hotspot"
MDNS_HOSTNAME      = "thermo.local"
ESP32_MAC          = "88:13:BF:6A:9F:1C"   # MAC de l'ESP32 cible

# =============================================================================
# UTILITAIRES D'AFFICHAGE
# =============================================================================

def sep(c="=", n=70):
    print(c * n)

def titre(texte):
    print()
    sep()
    print(f"  {texte}")
    sep()

def section(texte):
    print()
    sep("-")
    print(f"  >> {texte}")
    sep("-")

def ok(msg):    print(f"  [OK]     {msg}")
def info(msg):  print(f"  [INFO]   {msg}")
def warn(msg):  print(f"  [WARN]   {msg}")
def erreur(msg):print(f"  [ERREUR] {msg}")

def horodatage():
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")

# =============================================================================
# EXECUTION DE COMMANDES SYSTEME
# =============================================================================

def run(cmd, label=None, sudo=False):
    """
    Execute une commande shell et affiche le resultat.

    Parametres
    ----------
    cmd : str
        Commande a executer.
    label : str, optionnel
        Libelle affiche avant le resultat.
    sudo : bool
        Prefixe la commande avec sudo si True.

    Returns
    -------
    str
        Sortie standard de la commande, ou chaine vide en cas d'erreur.
    """
    if sudo and os.geteuid() != 0:
        full_cmd = f"sudo {cmd}"
    else:
        full_cmd = cmd

    if label:
        info(f"Commande : {full_cmd}")

    try:
        result = subprocess.run(
            full_cmd,
            shell=True,
            capture_output=True,
            text=True,
            timeout=15
        )
        output = result.stdout.strip()
        stderr = result.stderr.strip()

        if output:
            for line in output.splitlines():
                print(f"    {line}")
        if stderr and result.returncode != 0:
            for line in stderr.splitlines():
                warn(f"    stderr: {line}")

        return output

    except subprocess.TimeoutExpired:
        erreur(f"Timeout lors de l'execution de : {full_cmd}")
        return ""
    except Exception as e:
        erreur(f"Erreur execution '{full_cmd}' : {e}")
        return ""

# =============================================================================
# SECTION 1 : ETAT DE L'INTERFACE WLAN0
# =============================================================================

def diagnostic_interface():
    """Analyse l'etat de l'interface WiFi wlan0."""

    section("Interface WiFi wlan0")

    # Etat general de l'interface
    info("Etat general de wlan0 :")
    run("ip link show wlan0")

    info("Adresse IP de wlan0 :")
    run("ip addr show wlan0")

    info("Parametres radio (frequence, canal, puissance) :")
    run("iw dev wlan0 info", sudo=True)

# =============================================================================
# SECTION 2 : CONFIGURATION NETWORKMANAGER
# =============================================================================

def diagnostic_networkmanager():
    """Analyse la configuration du hotspot dans NetworkManager."""

    section("Configuration NetworkManager (hotspot)")

    info("Connexions actives :")
    run("nmcli connection show --active")

    info(f"Detail du profil '{DEFAULT_CON_NAME}' :")
    output = run(f"sudo nmcli -s connection show {DEFAULT_CON_NAME}")

    # Extraire les lignes cles
    cles = ["ssid", "psk", "band", "channel", "mode", "method",
            "addresses", "autoconnect", "key-mgmt"]
    info("Parametres cles du hotspot :")
    if output:
        for line in output.splitlines():
            for cle in cles:
                if cle in line.lower():
                    print(f"    {line.strip()}")
                    break

# =============================================================================
# SECTION 3 : PARE-FEU NFTABLES
# =============================================================================

def diagnostic_nftables():
    """Analyse les regles nftables actives sur wlan0."""

    section("Regles pare-feu nftables")

    info("Regles nftables actives (table nm-shared-wlan0) :")
    output = run("sudo nft list ruleset 2>/dev/null || echo 'nftables absent'")

    if output:
        # Analyse des regles reject
        rejets = [l for l in output.splitlines() if "reject" in l.lower()]
        if rejets:
            warn("Regles REJECT detectees sur wlan0 :")
            for r in rejets:
                warn(f"    {r.strip()}")
            warn("Ces regles peuvent bloquer la connexion de l'ESP32 !")
        else:
            ok("Aucune regle REJECT detectee.")

        # Verifier presence NAT masquerade
        if "masquerade" in output:
            ok("NAT masquerade actif (partage de connexion operationnel).")
        else:
            warn("NAT masquerade absent -- le partage de connexion peut ne pas fonctionner.")

# =============================================================================
# SECTION 4 : SERVEUR DHCP (DNSMASQ)
# =============================================================================

def diagnostic_dhcp():
    """Verifie que dnsmasq est actif et examine les baux DHCP."""

    section("Serveur DHCP (dnsmasq)")

    info("Processus dnsmasq en cours :")
    output = run("ps aux | grep dnsmasq | grep -v grep")

    if output:
        ok("dnsmasq est en cours d'execution.")
        # Extraire l'adresse d'ecoute et la plage DHCP
        for line in output.splitlines():
            if "listen-address" in line:
                addr = [p for p in line.split() if "listen-address" in p]
                if addr:
                    info(f"Adresse d'ecoute : {addr[0]}")
            if "dhcp-range" in line:
                plage = [p for p in line.split() if "dhcp-range" in p]
                if plage:
                    info(f"Plage DHCP : {plage[0]}")
    else:
        erreur("dnsmasq ne tourne pas ! Le serveur DHCP est inactif.")
        erreur("Aucun client ne pourra obtenir d'adresse IP.")

    # Fichier de baux DHCP
    info("Baux DHCP attribues (clients ayant obtenu une IP) :")
    leases_file = "/var/lib/NetworkManager/dnsmasq-wlan0.leases"
    output = run(f"sudo cat {leases_file} 2>/dev/null || echo 'VIDE OU INACCESSIBLE'")

    if not output or "VIDE" in output or "INACCESSIBLE" in output:
        warn("Aucun bail DHCP -- aucun client n'a obtenu d'adresse IP.")
        warn("L'ESP32 ne recoit pas d'IP malgre la connexion WiFi.")
    else:
        ok("Baux DHCP trouves :")
        # Chercher la MAC de l'ESP32
        if ESP32_MAC.lower() in output.lower():
            ok(f"MAC de l'ESP32 ({ESP32_MAC}) presente dans les baux !")
        else:
            warn(f"MAC de l'ESP32 ({ESP32_MAC}) absente des baux.")
            warn("L'ESP32 ne recoit pas d'adresse IP du hotspot.")

# =============================================================================
# SECTION 5 : CLIENTS WIFI ASSOCIES
# =============================================================================

def diagnostic_clients_wifi():
    """Liste les clients WiFi associes au hotspot."""

    section("Clients WiFi associes au hotspot (iw station dump)")

    output = run("sudo iw dev wlan0 station dump")

    if not output:
        warn("Aucun client WiFi associe au hotspot.")
        warn(f"L'ESP32 ({ESP32_MAC}) ne parvient pas a s'associer.")
        warn("Cause probable : echec d'authentification WPA2.")
    else:
        ok("Clients associes detectes :")
        if ESP32_MAC.lower() in output.lower():
            ok(f"L'ESP32 ({ESP32_MAC}) est bien associe au hotspot WiFi !")
        else:
            warn(f"L'ESP32 ({ESP32_MAC}) n'est PAS dans la liste des clients.")

# =============================================================================
# SECTION 6 : LOGS NETWORKMANAGER
# =============================================================================

def diagnostic_logs_nm():
    """Affiche les logs NetworkManager recents lies au WiFi."""

    section("Logs NetworkManager (30 dernieres secondes)")

    info("Recherche de tentatives de connexion WiFi recentes :")
    output = run(
        "sudo journalctl -u NetworkManager --since '2 minutes ago' "
        "--no-pager 2>/dev/null | grep -iE 'wlan0|hotspot|station|auth|assoc|dhcp|88:13' "
        "| tail -30"
    )

    if not output:
        warn("Aucun log recent trouve. Redemarrez l'ESP32 et relancez ce script.")
    else:
        # Chercher les erreurs d'authentification
        for line in output.splitlines():
            line_lower = line.lower()
            if any(k in line_lower for k in ["fail", "error", "reject", "denied", "wrong"]):
                erreur(f"  {line.strip()}")
            elif any(k in line_lower for k in ["assoc", "auth", "connected", "dhcp"]):
                ok(f"  {line.strip()}")
            else:
                info(f"  {line.strip()}")

# =============================================================================
# SECTION 7 : RESOLUTION MDNS ET TEST HTTP
# =============================================================================

def test_mdns(hostname):
    """Tente de resoudre le nom mDNS thermo.local."""

    section(f"Resolution mDNS de {hostname}")

    try:
        ip = socket.gethostbyname(hostname)
        ok(f"Resolution reussie : {hostname} -> {ip}")
        return ip
    except socket.gaierror as e:
        erreur(f"Resolution mDNS echouee : {e}")
        erreur("L'ESP32 n'est pas visible sur le reseau ou mDNS ne fonctionne pas.")
        erreur("Verifiez qu'Avahi est actif : sudo systemctl status avahi-daemon")
        return None

def test_ping(ip):
    """Ping vers l'IP de l'ESP32."""

    section(f"Ping vers {ip}")

    output = run(f"ping -c 3 -W 2 {ip}")
    if "3 received" in output or "3 paquets" in output:
        ok(f"Ping reussi vers {ip} -- ESP32 joignable.")
        return True
    elif "0 received" in output or "0 recu" in output:
        erreur(f"Ping echoue vers {ip} -- ESP32 ne repond pas.")
        return False
    else:
        warn("Resultat ping ambigu -- voir ci-dessus.")
        return False

def test_http(url, timeout, repeat):
    """
    Effectue N requetes HTTP GET sur la route /api de l'ESP32.

    Affiche la temperature retournee ou le detail de l'erreur.
    """

    section(f"Test HTTP GET {url}  ({repeat} tentative(s))")

    if not HAS_REQUESTS:
        erreur("Le module 'requests' n'est pas installe.")
        erreur("Installer avec : pip install requests")
        return

    succes = 0
    echecs = 0

    for i in range(1, repeat + 1):
        info(f"Tentative {i}/{repeat} ...")
        t_debut = time.time()

        try:
            response = requests.get(url, timeout=timeout)
            duree = time.time() - t_debut

            if response.status_code == 200:
                valeur = response.text.strip()
                succes += 1

                if valeur == "-999.0":
                    warn(f"  HTTP 200 mais capteur DS18B20 en erreur (valeur=-999.0)")
                else:
                    try:
                        temp = float(valeur)
                        ok(f"  Temperature : {temp:.1f} degC  "
                           f"(duree : {duree*1000:.0f} ms)")
                    except ValueError:
                        warn(f"  Reponse inattendue : '{valeur}'")
            else:
                echecs += 1
                erreur(f"  HTTP {response.status_code} -- reponse inattendue.")

        except requests.exceptions.ConnectionError as e:
            echecs += 1
            duree = time.time() - t_debut
            erreur(f"  Erreur connexion ({duree*1000:.0f} ms) : {e}")

        except requests.exceptions.Timeout:
            echecs += 1
            erreur(f"  Timeout apres {timeout}s -- ESP32 injoignable.")

        except requests.exceptions.RequestException as e:
            echecs += 1
            erreur(f"  Erreur reseau : {type(e).__name__} : {e}")

        # Pause entre les tentatives
        if i < repeat:
            time.sleep(2)

    # Bilan
    print()
    sep("-")
    info(f"Bilan HTTP : {succes} succes / {echecs} echecs sur {repeat} tentative(s).")
    if succes == repeat:
        ok("Connexion HTTP a l'ESP32 : OPERATIONNELLE.")
    elif succes > 0:
        warn("Connexion HTTP a l'ESP32 : INSTABLE.")
    else:
        erreur("Connexion HTTP a l'ESP32 : ECHEC TOTAL.")

# =============================================================================
# PROGRAMME PRINCIPAL
# =============================================================================

def main():
    parser = argparse.ArgumentParser(
        description="Diagnostic WiFi et test connexion ESP32 thermometre"
    )
    parser.add_argument(
        "--url",
        default=DEFAULT_URL,
        help=f"URL de la route /api de l'ESP32 (defaut : {DEFAULT_URL})"
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT,
        help=f"Timeout HTTP en secondes (defaut : {DEFAULT_TIMEOUT})"
    )
    parser.add_argument(
        "--repeat",
        type=int,
        default=DEFAULT_REPEAT,
        help=f"Nombre de tentatives HTTP (defaut : {DEFAULT_REPEAT})"
    )
    parser.add_argument(
        "--http-only",
        action="store_true",
        help="Effectue uniquement le test HTTP (sans diagnostic reseau)"
    )
    args = parser.parse_args()

    titre(f"Diagnostic WiFi ESP32 Thermometre -- {horodatage()}")
    info(f"URL cible    : {args.url}")
    info(f"Timeout HTTP : {args.timeout} s")
    info(f"Repetitions  : {args.repeat}")
    info(f"MAC ESP32    : {ESP32_MAC}")

    if not args.http_only:
        # --- Diagnostic reseau complet ---
        diagnostic_interface()
        diagnostic_networkmanager()
        diagnostic_nftables()
        diagnostic_dhcp()
        diagnostic_clients_wifi()
        diagnostic_logs_nm()

    # --- Test de connexion ESP32 ---
    titre("Test de connexion a l'ESP32")

    ip = test_mdns(MDNS_HOSTNAME)
    if ip:
        test_ping(ip)

    test_http(args.url, args.timeout, args.repeat)

    # --- Conclusion ---
    titre(f"Fin du diagnostic -- {horodatage()}")
    info("En cas d'echec, verifiez :")
    info("  1. L'ESP32 est alimente et son firmware est flashe.")
    info("  2. Le hotspot RPI-HOTSPOT est actif (nmcli connection show --active).")
    info(f"  3. L'ESP32 est bien associe (sudo iw dev wlan0 station dump).")
    info("  4. L'ESP32 a obtenu une IP (sudo cat /var/lib/NetworkManager/dnsmasq-wlan0.leases).")
    info("  5. Avahi est actif pour la resolution mDNS (sudo systemctl status avahi-daemon).")


if __name__ == "__main__":
    main()
