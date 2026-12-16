#!/usr/bin/env bash
# Installe les dotfiles sur la machine courante. Idempotent : relançable à volonté.
#
#   ./install.sh                 # détecte le profil
#   ./install.sh --profile popos # force un profil
#   ./install.sh --no-packages   # stow + thème seulement, aucune install système
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP="$HOME/.dotfiles-backup/$(date +%Y%m%d-%H%M%S)"
PROFILE=""
DO_PACKAGES=1
BACKED_UP=0
# Vide = « celui qui est actif, sinon le défaut ». Voir --theme plus bas : sur
# Pop!_OS il n'y a pas de thème actif à lire, c'est le seul moyen d'en choisir un.
THEME_ARG=""

while [[ $# -gt 0 ]]; do
  case $1 in
    --profile)
      [[ $# -ge 2 ]] || { echo "--profile attend un nom de profil" >&2; exit 1; }
      PROFILE="$2"; shift 2 ;;
    --no-packages) DO_PACKAGES=0; shift ;;
    --theme)
      [[ $# -ge 2 ]] || { echo "--theme attend un nom de thème" >&2; exit 1; }
      THEME_ARG="$2"; shift 2 ;;
    *) echo "option inconnue: $1" >&2; exit 1 ;;
  esac
done

say() { printf '\033[1;32m::\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
have() { command -v "$1" &>/dev/null; }

# ── détection du profil ──────────────────────────────────────────────────────
detect_profile() {
  local id=""
  [[ -r /etc/os-release ]] && id="$(. /etc/os-release && echo "$ID")"
  # Omarchy 4 est un paquet pacman : la base vit dans /usr/share/omarchy, et
  # ~/.local/share/omarchy n'est plus qu'un lien de compatibilité posé par la
  # migration. Tester les deux — le lien peut disparaître d'une version à
  # l'autre, /usr/share/omarchy non, et $OMARCHY_PATH n'est pas dans
  # l'environnement d'un shell non interactif.
  if [[ -d ${OMARCHY_PATH:-/usr/share/omarchy} || -d $HOME/.local/share/omarchy ]]; then echo omarchy
  elif [[ $id == pop || $id == ubuntu || $id == debian ]]; then echo popos
  elif [[ $id == arch ]]; then echo omarchy
  else echo ""
  fi
}

[[ -n $PROFILE ]] || PROFILE="$(detect_profile)"
[[ -n $PROFILE ]] || { echo "profil indétectable, utilise --profile <omarchy|popos>" >&2; exit 1; }
[[ -d "$ROOT/$PROFILE" ]] || {
  echo "profil inconnu: $PROFILE (disponibles: omarchy popos)" >&2; exit 1; }
say "profil: $PROFILE"

# ── paquets système ──────────────────────────────────────────────────────────
bootstrap_popos() {
  say "paquets apt"
  sudo apt-get update -qq
  sudo apt-get install -y --no-install-recommends \
    stow tmux git curl unzip fontconfig ca-certificates jq python3

  # pcscd : l'accès CCID à l'applet PIV de la YubiKey, d'où age tire la clé de
  # déchiffrement des secrets. Sans lui, `dots-secrets` ne voit aucun token.
  sudo apt-get install -y --no-install-recommends pcscd
  # wl-clipboard : COSMIC est sous Wayland, et Claude Code y lit les images
  # collées avec wl-paste. xclip ne voit que le presse-papiers de XWayland,
  # où une capture d'écran n'arrive qu'en texte — Ctrl+V ne collait rien.
  sudo apt-get install -y --no-install-recommends wl-clipboard
  enable_pcscd

  # ykman : le seul outil qui inspecte et reconfigure les applets du token —
  # lister les identifiants résidents, retirer l'applet OTP, remettre un PIN,
  # voir le numéro de série. Rien dans ce dépôt n'en dépend au quotidien, mais
  # sans lui un token qui se comporte mal est une boîte noire.
  #
  # L'applet OTP en particulier mérite d'être retirée si elle ne sert pas
  # (`ykman otp delete 1`) : elle tape une chaîne à chaque touche reçue hors
  # d'une demande FIDO — dans un terminal, un champ de mot de passe ou une
  # messagerie. Une touche mal placée devient un accident, pas un non-événement.
  sudo apt-get install -y --no-install-recommends yubikey-manager

  # Sans terminal, ssh ne demande PAS la passphrase : il appelle un programme
  # externe, et s'il n'en trouve aucun il abandonne sans rien afficher. Le
  # paquet enregistre /usr/bin/ssh-askpass via update-alternatives, chemin que
  # ssh cherche par défaut. Voir SSH_ASKPASS dans .config/bash/init.bash.
  sudo apt-get install -y --no-install-recommends ssh-askpass-gnome

  # Mises à jour de sécurité automatiques. apt-daily.timer et
  # apt-daily-upgrade.timer tournent DÉJÀ — le paquet apt les arme d'office —
  # mais sans unattended-upgrades ils n'ont rien à exécuter. Le mécanisme était
  # donc en place et ne faisait rien.
  sudo apt-get install -y --no-install-recommends unattended-upgrades
  setup_auto_updates

  setup_dns_over_tls

  # Erlang est compilé depuis les sources par mise (kerl) : sans ces headers,
  # le configure échoue sur "No curses library functions found" et entraîne
  # Elixir avec lui. Omarchy fournit déjà l'équivalent côté Arch.
  sudo apt-get install -y --no-install-recommends \
    build-essential autoconf m4 libncurses-dev libssl-dev

  if ! have mise; then
    say "installation de mise"
    curl -fsSL https://mise.run | sh
    export PATH="$HOME/.local/bin:$PATH"
  fi

  install_gitleaks
  install_touch_detector
  setup_tailscale
  setup_webcam

  install_nerd_font
  install_ghostty_deb
  install_herdr_app
}

bootstrap_omarchy() {
  say "paquets pacman"
  sudo pacman -S --needed --noconfirm stow jq python
  have mise || sudo pacman -S --needed --noconfirm mise
  # Voir bootstrap_popos : même rôle, noms de paquets Arch. ccid est le pilote
  # que pcsclite charge pour la YubiKey ; pcsclite seul ne suffit pas.
  sudo pacman -S --needed --noconfirm pcsclite ccid
  enable_pcscd

  # Voir bootstrap_popos : même rôle, même nom de paquet.
  sudo pacman -S --needed --noconfirm yubikey-manager

  # Voir bootstrap_popos. Arch n'a pas d'update-alternatives : le binaire garde
  # son nom propre, c'est SSH_ASKPASS qui fait le pont.
  sudo pacman -S --needed --noconfirm ksshaskpass

  # libfido2 : tout l'accès FIDO d'OpenSSH — clés sk, `ssh-keygen -K`. Debian
  # en fait une dépendance dure d'openssh-client, Arch une simple optdepend :
  # sans elle ssh-sk-helper ne se charge même pas, et l'échec ne parle ni de
  # FIDO ni de YubiKey ("libfido2.so.1: cannot open shared object file", puis
  # "unexpected internal error"). La YubiKey n'y est pour rien.
  sudo pacman -S --needed --noconfirm libfido2

  # Voir install_gitleaks : ici le dépôt suit l'amont, le paquet suffit.
  sudo pacman -S --needed --noconfirm gitleaks

  # Voir install_touch_detector : le paquet Arch suit l'amont et livre les
  # unités systemd, il ne reste qu'à les activer.
  sudo pacman -S --needed --noconfirm yubikey-touch-detector
  enable_touch_detector

  # Voir install_herdr_app : même installateur, Omarchy ne fournit que herdr TUI.
  install_herdr_app

  setup_audit

  # Voir setup_tailscale : même rôle, et ici encore aucun `tailscale up`.
  sudo pacman -S --needed --noconfirm tailscale
  enable_tailscaled

  # Voir setup_dns_over_tls : rien de spécifique à la distribution, c'est du
  # systemd-resolved des deux côtés. Omarchy laisse resolved actif, la fonction
  # se dégrade d'elle-même en avertissement si ce n'était pas le cas.
  setup_dns_over_tls

  # Volontairement PAS d'équivalent d'unattended-upgrades ici. Arch n'a pas de
  # dépôt de sécurité séparé : automatiser, ce serait lancer un `pacman -Syu`
  # complet sans surveillance, avec son risque de mise à jour partielle et ses
  # interventions manuelles annoncées sur la page d'accueil. Sur Arch, la mise
  # à jour reste un geste conscient — c'est le contrat de la distribution.
  # ghostty, tmux, la police et le reste sont déjà fournis par Omarchy.
}

# Ce que l'installation du paquet ne fait pas : APT::Periodic reste à zéro tant
# que ce fichier n'existe pas, et unattended-upgrades ne s'exécute jamais.
# 1 = tous les jours. Les origines autorisées restent celles de la distribution
# (50unattended-upgrades), soit les dépôts de SÉCURITÉ uniquement : on ne veut
# pas qu'un poste de travail bascule de version majeure pendant la nuit.
#
# Pas de redémarrage automatique non plus : une machine de bureau qui redémarre
# seule fait perdre du travail. Les correctifs de noyau attendent donc le
# prochain reboot manuel, ce qui est le compromis habituel sur un poste.
setup_auto_updates() {
  local f=/etc/apt/apt.conf.d/20auto-upgrades
  local want='APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";'
  [[ -f $f ]] && [[ "$(cat "$f")" == "$want" ]] && return 0
  printf '%s\n' "$want" | sudo tee "$f" >/dev/null \
    && say "mises à jour de sécurité automatiques activées" \
    || warn "APT::Periodic non configuré — pas de mise à jour automatique"
}

# Le DNS est le seul protocole du poste qui parte encore en clair. Chaque nom
# résolu — donc chaque site, chaque app, chaque machine contactée — est lisible
# par qui tient un maillon du chemin, à commencer par le FAI. Le contenu est en
# TLS depuis longtemps ; la liste de ce qu'on consulte, non.
#
# Ce que fait ce réglage, en deux moitiés qui ne valent que réunies :
#
# 1. Le drop-in impose DNSOverTLS=yes (STRICT : resolved refuse de résoudre
#    plutôt que de retomber en clair — 'opportunistic' se laisse dégrader par
#    un attaquant qui coupe le 853, ce qui n'offre aucune garantie).
#    Le '#nom' après chaque adresse n'est pas décoratif : c'est le nom attendu
#    dans le certificat. Sans lui, le TLS chiffre vers n'importe qui.
#    FallbackDNS vidé explicitement : les serveurs compilés en dur dans
#    systemd sont interrogés en clair, ce qui rouvrirait exactement le trou.
#
# 2. ipv4/ipv6.ignore-auto-dns sur les liens PHYSIQUES. Sans ça le drop-in ne
#    sert à rien : le DHCP de la box annonce ses propres serveurs (ici un
#    résolveur local puis 1.1.1.1 et 8.8.8.8), resolved les monte sur le lien
#    avec +DefaultRoute, et les interroge en clair par-dessus la config
#    globale. C'était l'état constaté : 'Current DNS Server: 1.1.1.1', en UDP.
#
# tailscale0 est délibérément ÉPARGNÉ : tailscaled y pose 100.100.100.100 pour
# MagicDNS avec un domaine de routage propre au tailnet. Lui appliquer
# ignore-auto-dns casserait la résolution des noms de machines du réseau privé,
# sans rien chiffrer de plus — ce lien ne sort pas sur Internet.
setup_dns_over_tls() {
  local d=/etc/systemd/resolved.conf.d f=/etc/systemd/resolved.conf.d/90-dns-over-tls.conf
  local want='[Resolve]
DNS=1.1.1.1#cloudflare-dns.com 1.0.0.1#cloudflare-dns.com 9.9.9.9#dns.quad9.net 149.112.112.112#dns.quad9.net 2606:4700:4700::1111#cloudflare-dns.com 2620:fe::fe#dns.quad9.net
FallbackDNS=
Domains=~.
DNSOverTLS=yes
DNSSEC=allow-downgrade'

  # Pas de resolved en service : le drop-in serait un fichier mort et
  # ignore-auto-dns couperait la résolution sans rien mettre à la place.
  if ! systemctl is-active systemd-resolved &>/dev/null; then
    warn "systemd-resolved inactif — DNS laissé tel quel, rien à chiffrer ici"
    return 0
  fi

  if [[ ! -f $f ]] || [[ "$(cat "$f" 2>/dev/null)" != "$want" ]]; then
    sudo mkdir -p "$d"
    printf '%s\n' "$want" | sudo tee "$f" >/dev/null || {
      warn "DNS-over-TLS non configuré — les requêtes restent en clair"; return 0; }
    sudo systemctl restart systemd-resolved \
      || warn "systemd-resolved non redémarré — le drop-in n'est pas actif"
    say "DNS-over-TLS strict (Cloudflare + Quad9, certificat vérifié)"
  fi

  # Seuls les liens physiques. 'nmcli con show --active' donne aussi les ponts
  # docker et tailscale0, qu'on ne veut pas toucher — d'où le filtre sur TYPE.
  have nmcli || return 0
  local name type changed=0
  while IFS=: read -r name type; do
    case "$type" in 802-3-ethernet|802-11-wireless) ;; *) continue ;; esac
    [[ "$(nmcli -g ipv4.ignore-auto-dns con show "$name" 2>/dev/null)" == yes ]] \
      && [[ "$(nmcli -g ipv6.ignore-auto-dns con show "$name" 2>/dev/null)" == yes ]] \
      && continue
    sudo nmcli con mod "$name" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes \
      && changed=1 \
      || warn "$name : DNS du DHCP toujours actif, il court-circuite le DoT"
  done < <(nmcli -t -f NAME,TYPE con show --active 2>/dev/null)

  if [[ $changed -eq 1 ]]; then
    # Sans réapplication, l'ancien bail reste monté sur le lien jusqu'au
    # prochain cycle réseau : le changement serait invisible à la vérification.
    while IFS=: read -r name type; do
      case "$type" in 802-3-ethernet|802-11-wireless) sudo nmcli con up "$name" &>/dev/null || true ;; esac
    done < <(nmcli -t -f NAME,TYPE con show --active 2>/dev/null)
    say "serveurs DNS du DHCP ignorés sur les liens physiques"
  fi
}

# Le socket plutôt que le service : pcscd est activé à la demande, il ne tourne
# que le temps d'une opération sur le token au lieu de rester résident.
enable_pcscd() {
  systemctl is-enabled pcscd.socket &>/dev/null && return 0
  sudo systemctl enable --now pcscd.socket 2>/dev/null \
    || warn "pcscd non activé — 'dots-secrets' ne verra pas la YubiKey"
}

install_nerd_font() {
  local dir="$HOME/.local/share/fonts"
  if fc-list 2>/dev/null | grep -qi "JetBrainsMono Nerd Font"; then
    say "JetBrainsMono Nerd Font déjà présente"; return 0
  fi
  say "installation de JetBrainsMono Nerd Font"
  mkdir -p "$dir"
  local tmp; tmp="$(mktemp -d)"
  if curl -fsSL -o "$tmp/jbm.zip" \
      https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.zip; then
    unzip -qo "$tmp/jbm.zip" -d "$dir/JetBrainsMono"
    fc-cache -f "$dir" >/dev/null
  else
    warn "téléchargement de la police échoué — à installer à la main"
  fi
  rm -rf "$tmp"
}

# Tailscale : le seul moyen d'ENTRER sur ces machines. Tout le reste du dépôt
# organise des flux sortants ; ici on ouvre une porte, et le choix de sa forme
# compte plus que sa configuration.
#
# Ce que la fonction ne fait PAS, délibérément : `tailscale up`. Rattacher la
# machine à un réseau est une décision, pas une étape d'installation — elle
# demande une authentification interactive et lie le poste à un compte. Le
# script installe la serrure ; c'est toi qui décides à quelle porte elle va.
#
# Aucun openssh-server n'est installé : voir README, « Accès distant ». Le SSH
# de Tailscale authentifie par l'identité du PAIR dans le réseau maillé, pas
# par une clé posée sur le téléphone — ce qui évite d'y déposer la clé
# logicielle qu'on vient de retirer partout ailleurs.
setup_tailscale() {
  have tailscale && { say "tailscale déjà présent"; enable_tailscaled; return 0; }
  say "installation de tailscale"

  local cn keyring list
  cn="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-noble}}")"
  keyring=/usr/share/keyrings/tailscale-archive-keyring.gpg
  list=/etc/apt/sources.list.d/tailscale.list

  if ! curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$cn.noarmor.gpg" \
       | sudo tee "$keyring" >/dev/null; then
    warn "clé du dépôt tailscale non récupérée — rien installé"; return 0
  fi
  if ! curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$cn.tailscale-keyring.list" \
       | sudo tee "$list" >/dev/null; then
    warn "liste du dépôt tailscale non récupérée — rien installé"; return 0
  fi

  sudo apt-get update -qq
  sudo apt-get install -y --no-install-recommends tailscale || {
    warn "installation de tailscale échouée"; return 0; }
  enable_tailscaled
}

# Le démon tourne mais n'est rattaché à rien tant que `tailscale up` n'a pas été
# lancé : il écoute, il ne rejoint aucun réseau, il n'expose rien.
enable_tailscaled() {
  systemctl is-enabled --quiet tailscaled 2>/dev/null && return 0
  sudo systemctl enable --now tailscaled \
    && say "tailscaled activé (aucun réseau rejoint — voir README, Accès distant)" \
    || warn "tailscaled non activé"
}

# ── webcam pilotable à distance ──────────────────────────────────────────────
# Voir README, « Caméra », et common/.local/bin/dots-cam. Volontairement côté
# popos seulement : la caméra est sur le poste fixe, et `ustreamer` n'est pas
# dans les dépôts officiels d'Arch.
#
# L'ajout au groupe `video` n'est pas du confort. Sans lui, l'accès à
# /dev/video0 ne tient qu'à l'ACL que logind pose pour la session graphique
# ACTIVE : la caméra marcherait tant qu'on est assis devant, et échouerait
# précisément quand on est loin — le seul moment où elle sert. Une reconnexion
# est nécessaire pour que le groupe prenne effet.
setup_webcam() {
  sudo apt-get install -y --no-install-recommends ustreamer v4l-utils fswebcam

  if id -nG "$USER" | tr ' ' '\n' | grep -qx video; then
    return 0
  fi
  sudo usermod -aG video "$USER" \
    && say "ajouté au groupe video — RECONNEXION nécessaire pour que ça prenne" \
    || warn "ajout au groupe video échoué : la caméra ne marchera que session ouverte"
}

# gitleaks : le dernier filet avant publication. .gitignore et le filtre autoMode
# ne couvrent que les fuites ANTICIPÉES — un chemin qu'on a pensé à interdire.
# gitleaks regarde le contenu, pas le nom du fichier.
#
# Volontairement PAS le paquet apt : Ubuntu livre 8.16 (mi-2023), dont le jeu de
# règles ignore par exemple les clés Anthropic (`sk-ant-`) — vérifié. Pour un
# scanner, la fraîcheur des règles EST la fonction ; une version figée donne
# surtout l'illusion d'être couvert. Arch suit l'amont, voir bootstrap_omarchy.
install_gitleaks() {
  have gitleaks && { say "gitleaks déjà présent ($(gitleaks version 2>/dev/null))"; return 0; }
  say "installation de gitleaks (binaire amont)"

  local tmp arch ver url sums
  case "$(uname -m)" in
    x86_64)  arch=x64 ;;
    aarch64) arch=arm64 ;;
    *) warn "architecture $(uname -m) non gérée pour gitleaks — installe-le à la main"; return 0 ;;
  esac

  ver="$(curl -fsSL https://api.github.com/repos/gitleaks/gitleaks/releases/latest \
        | grep -o '"tag_name": *"v[^"]*"' | head -1 | grep -o 'v[0-9.]*' || true)"
  [[ -n $ver ]] || { warn "version de gitleaks introuvable — passe"; return 0; }

  tmp="$(mktemp -d)"
  url="https://github.com/gitleaks/gitleaks/releases/download/$ver"
  if ! curl -fsSL -o "$tmp/gl.tar.gz" "$url/gitleaks_${ver#v}_linux_${arch}.tar.gz" \
     || ! curl -fsSL -o "$tmp/sums" "$url/gitleaks_${ver#v}_checksums.txt"; then
    warn "téléchargement de gitleaks échoué — passe"; rm -rf "$tmp"; return 0
  fi

  # Un scanner de secrets qu'on installe sans vérifier son empreinte, c'est se
  # fier au transfert pour l'outil censé ne pas se fier au reste.
  mv "$tmp/gl.tar.gz" "$tmp/gitleaks_${ver#v}_linux_${arch}.tar.gz"
  if ! (cd "$tmp" && sha256sum --ignore-missing -c sums >/dev/null 2>&1); then
    warn "empreinte SHA256 de gitleaks invalide — RIEN n'est installé"; rm -rf "$tmp"; return 1
  fi

  tar xzf "$tmp/gitleaks_${ver#v}_linux_${arch}.tar.gz" -C "$tmp" gitleaks \
    && install -Dm755 "$tmp/gitleaks" "$HOME/.local/bin/gitleaks" \
    && say "gitleaks $ver installé dans ~/.local/bin" \
    || warn "installation de gitleaks échouée"
  rm -rf "$tmp"
}

# L'app Herdr : multiplexeur et fenêtre des agents (voir « Multiplexeur » dans
# le README). Ni paquet apt ni AUR : l'installateur officiel la pose dans
# ~/.local/share/herdr-app, sans sudo, avec herdr-core (`hc`) s'il manque. Il
# vérifie le SHA-256 de l'archive. Lancé seulement si l'app est absente : elle se
# met ensuite à jour d'elle-même, herdr-core compris.
install_herdr_app() {
  if [[ -x "$HOME/.local/bin/herdr-app" ]] || have herdr-app; then
    say "app Herdr déjà présente"
    return 0
  fi
  say "installation de l'app Herdr (et de herdr-core)"
  curl -fsSL https://releases.herdr.dev/app/install.sh | sh \
    || warn "installation de l'app Herdr échouée — https://github.com/herdrdev/herdr-app"
}

# yubikey-touch-detector : une notification quand la YubiKey attend une touche.
# Sans elle, un commit signé ou un push semble simplement figé — rien ne dit
# qu'il attend un doigt. La config est commune, voir
# common/.config/yubikey-touch-detector/service.conf.
#
# Pop!_OS 24.04 n'a pas le paquet (Ubuntu ne l'a qu'à partir de 26.04, et en
# 1.12, avant le renommage des options). On prend donc le binaire amont, vérifié
# comme gitleaks. Il ne demande que libgpgme.so.11 et glibc 2.34 — vérifié sur
# la 1.15.0 avec objdump. Sans paquet, pas d'unités systemd non plus : on les
# écrit nous-mêmes, à l'identique de celles de l'amont, au chemin du binaire près.
install_touch_detector() {
  local bin="$HOME/.local/bin/yubikey-touch-detector"
  local units="$HOME/.config/systemd/user"

  if [[ -x $bin ]]; then
    say "yubikey-touch-detector déjà présent"
  else
    say "installation de yubikey-touch-detector (binaire amont)"
    local tmp arch ver url
    case "$(uname -m)" in
      x86_64)  arch=x86_64 ;;
      aarch64) arch=aarch64 ;;
      *) warn "architecture $(uname -m) non gérée pour yubikey-touch-detector — passe"; return 0 ;;
    esac

    sudo apt-get install -y --no-install-recommends libgpgme11t64

    ver="$(curl -fsSL https://api.github.com/repos/max-baz/yubikey-touch-detector/releases/latest \
          | grep -o '"tag_name": *"[^"]*"' | head -1 | grep -o '[0-9][0-9.]*' || true)"
    [[ -n $ver ]] || { warn "version de yubikey-touch-detector introuvable — passe"; return 0; }

    tmp="$(mktemp -d)"
    url="https://github.com/max-baz/yubikey-touch-detector/releases/download/$ver"
    if ! curl -fsSL -o "$tmp/yubikey-touch-detector-$arch-linux-gnu" "$url/yubikey-touch-detector-$arch-linux-gnu" \
       || ! curl -fsSL -o "$tmp/sums" "$url/SHA256SUMS"; then
      warn "téléchargement de yubikey-touch-detector échoué — passe"; rm -rf "$tmp"; return 0
    fi
    if ! (cd "$tmp" && sha256sum --ignore-missing -c sums >/dev/null 2>&1); then
      warn "empreinte SHA256 de yubikey-touch-detector invalide — RIEN n'est installé"; rm -rf "$tmp"; return 1
    fi
    install -Dm755 "$tmp/yubikey-touch-detector-$arch-linux-gnu" "$bin" \
      && say "yubikey-touch-detector $ver installé dans ~/.local/bin" \
      || { warn "installation de yubikey-touch-detector échouée"; rm -rf "$tmp"; return 0; }
    rm -rf "$tmp"
  fi

  mkdir -p "$units"
  cat >"$units/yubikey-touch-detector.socket" <<'UNIT'
[Unit]
Description=Unix socket activation for YubiKey touch detector service

[Socket]
ListenStream=%t/yubikey-touch-detector.socket
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
UNIT
  cat >"$units/yubikey-touch-detector.service" <<'UNIT'
[Unit]
Description=Detects when your YubiKey is waiting for a touch
Requires=yubikey-touch-detector.socket

[Service]
ExecStart=%h/.local/bin/yubikey-touch-detector
EnvironmentFile=-%E/yubikey-touch-detector/service.conf

[Install]
Also=yubikey-touch-detector.socket
WantedBy=default.target
UNIT
  systemctl --user daemon-reload 2>/dev/null || true
  enable_touch_detector
}

# Service UTILISATEUR, pas système : la notification doit atteindre le bus de la
# session graphique. Sans session (install en SSH, par exemple), on prévient au
# lieu d'échouer — il suffira de relancer la commande une fois connecté.
enable_touch_detector() {
  systemctl --user is-enabled --quiet yubikey-touch-detector.service 2>/dev/null && return 0
  systemctl --user enable --now yubikey-touch-detector.service 2>/dev/null \
    && say "yubikey-touch-detector activé (notification à chaque touche attendue)" \
    || warn "yubikey-touch-detector non activé — une fois en session : systemctl --user enable --now yubikey-touch-detector.service"
}

# Contrôle du poste pro : journal d'audit et outils de vérification. Côté
# Omarchy seulement : les règles surveillent des chemins propres à cette machine
# (Limine, mkinitcpio).
setup_audit() {
  sudo pacman -S --needed --noconfirm audit arch-audit lynis rkhunter

  sudo install -Dm640 "$ROOT/audit/50-poste.rules" /etc/audit/rules.d/50-poste.rules
  sudo systemctl enable --now auditd.service || { warn "auditd non activé"; return 0; }
  sudo augenrules --load >/dev/null || warn "règles d'audit non chargées — voir sudo augenrules --check"

  # journald lit aussi les événements d'audit : sans ça, tout est en double
  # dans le journal en plus de /var/log/audit/audit.log.
  sudo systemctl mask --now systemd-journald-audit.socket 2>/dev/null \
    || warn "systemd-journald-audit.socket non masqué — événements en double dans le journal"

  # La référence ne se pose qu'une fois : la refaire à chaque install validerait
  # sans le dire des binaires modifiés entre-temps.
  sudo test -s /var/lib/rkhunter/db/rkhunter.dat \
    || sudo rkhunter --propupd >/dev/null 2>&1 \
    || warn "référence rkhunter non créée — sudo rkhunter --propupd"
}

install_ghostty_deb() {
  have ghostty && { say "ghostty déjà présent"; return 0; }
  # Ghostty n'est ni dans les dépôts Ubuntu ni dans brew Linux.
  # Paquets non officiels mais maintenus : mkasberg/ghostty-ubuntu.
  say "installation de ghostty (.deb mkasberg/ghostty-ubuntu)"
  local relver tmp url
  # les .deb sont nommés ghostty_<ver>_amd64_<version ubuntu>.deb (ex: _24.04)
  relver="$(. /etc/os-release && echo "${VERSION_ID:-24.04}")"
  tmp="$(mktemp -d)"
  url="$(curl -fsSL https://api.github.com/repos/mkasberg/ghostty-ubuntu/releases/latest \
        | grep -o "https://[^\"]*_amd64_${relver}\.deb" | head -1 || true)"
  if [[ -z $url ]]; then
    warn "aucun .deb ghostty trouvé pour Ubuntu $relver — installe-le à la main:"
    warn "  https://github.com/mkasberg/ghostty-ubuntu/releases"
  elif curl -fsSL -o "$tmp/ghostty.deb" "$url"; then
    sudo apt-get install -y "$tmp/ghostty.deb"
  else
    warn "téléchargement de ghostty échoué: $url"
  fi
  rm -rf "$tmp"
}

# ATTENTION : toute fonction appelée depuis bootstrap_popos ou bootstrap_omarchy
# doit être définie AU-DESSUS de cette ligne. Bash lit le fichier de haut en bas
# et n'a pas connaissance d'une fonction déclarée plus bas : l'appel échoue sur
# un « command not found » qui ne dit pas que c'est un problème d'ordre.
if [[ $DO_PACKAGES -eq 1 ]]; then
  "bootstrap_$PROFILE"
else
  say "--no-packages : bootstrap système sauté"
fi

have stow || { echo "stow est requis" >&2; exit 1; }

# ── config git du dépôt (filtre de confidentialité + hooks) ──────────────────
# Le dépôt est public et common/.claude/settings.json porte un bloc
# autoMode.environment décrivant l'environnement de travail. Le filtre `clean`
# le retire à l'indexation ; la copie de travail le garde. Voir .gitattributes.
#
# `required = true` n'est pas décoratif : sans lui, un jq absent ou en erreur
# fait SILENCIEUSEMENT retomber git sur le contenu brut — le bloc partirait sur
# GitHub sans un mot. Avec, git refuse d'indexer plutôt que de publier.
setup_git_hygiene() {
  have jq || warn "jq absent : le filtre de confidentialité bloquera les commits (voulu)"
  git -C "$ROOT" config filter.claude-settings.clean ".githooks/claude-settings-filter clean"
  git -C "$ROOT" config filter.claude-settings.smudge ".githooks/claude-settings-filter smudge"
  git -C "$ROOT" config filter.claude-settings.required true
  git -C "$ROOT" config core.hooksPath .githooks
  say "filtre git de confidentialité configuré"
}

[[ -d "$ROOT/.git" ]] && setup_git_hygiene

# ── le poste fixe reste joignable ────────────────────────────────────────────
# Voir README, « Accès distant ». Une machine endormie n'a pas de tailscaled
# éveillé : elle est injoignable, et sans appareil allumé sur le LAN rien ne
# peut lui envoyer un Wake-on-LAN. Faute de relais, on renonce à la suspension
# automatique plutôt qu'à l'accès distant.
#
# L'écran, lui, continue de s'éteindre : ça économise l'essentiel sans couper
# le réseau. Seule la SUSPENSION est désactivée.
#
# Uniquement sur un châssis de bureau (3/4/6/7 au sens DMI) : sur un portable
# la suspension est un service rendu, pas une gêne, et le profil popos pourrait
# un jour tourner sur autre chose que cette tour.
setup_stay_awake() {
  local chassis f
  chassis="$(cat /sys/class/dmi/id/chassis_type 2>/dev/null || echo 0)"
  case "$chassis" in 3|4|6|7) ;; *) return 0 ;; esac

  f="$HOME/.config/cosmic/com.system76.CosmicIdle/v1/suspend_on_ac_time"
  [[ -d "${f%/*}" ]] || return 0                    # pas de COSMIC ici
  [[ -f $f && "$(cat "$f")" == "None" ]] && return 0

  # Format COSMIC : un Option<u64> sérialisé, sans retour à la ligne.
  if printf 'None' > "$f"; then
    say "suspension automatique désactivée (le poste doit rester joignable)"
  else
    warn "suspension auto NON désactivée — la machine sera injoignable endormie"
  fi
}

[[ $PROFILE == popos ]] && setup_stay_awake

# ── migration depuis l'ancien layout plat ────────────────────────────────────
# Avant e91b366 le dépôt ÉTAIT le paquet stow : tout vivait dans $ROOT/.config.
# Le refactor a renommé ces fichiers vers common/ et les profils, mais git ne
# déplace que ce qu'il suit : les fichiers ignorés (local.bash, zed/.env,
# tmux/plugins, dépendances nvim) restent échoués dans $ROOT/.config après un
# `git pull`, pendant que les liens de ~ pointent dans le vide.
# Bloc jetable : à supprimer une fois les deux machines passées.

# Déplace le contenu de $1 dans $2 sans jamais écraser — ce qui existe déjà côté
# paquet fait foi, le reste est signalé plutôt que perdu.
migrate_into() {
  local src="$1" dst="$2" e target
  for e in "$src"/* "$src"/.[!.]*; do
    [[ -e $e || -L $e ]] || continue
    target="$dst/${e##*/}"
    if [[ ! -e $target && ! -L $target ]]; then
      mv "$e" "$target"; say "migré: ${e#"$ROOT"/} -> ${target#"$ROOT"/}"
    elif [[ -d $e && ! -L $e && -d $target && ! -L $target ]]; then
      migrate_into "$e" "$target"
    else
      warn "conflit de migration, ancien gardé: ${e#"$ROOT"/}"
    fi
  done
  rmdir "$src" 2>/dev/null || true
}

migrate_flat_layout() {
  [[ -d "$ROOT/.config" ]] || return 0
  say "ancien layout détecté — migration de .config/ vers les paquets"
  local entry name dest pkg
  for entry in "$ROOT"/.config/* "$ROOT"/.config/.[!.]*; do
    [[ -e $entry || -L $entry ]] || continue
    name="${entry##*/}"
    # On ne migre que ce dont le nouveau layout a déjà un dossier : le reste
    # (values.yaml, Code/, alacritty/…) ne fait plus partie du repo et
    # atterrirait dans common/ non ignoré, donc à un doigt d'être committé.
    dest=""
    for pkg in common "$PROFILE"; do
      [[ -d "$ROOT/$pkg/.config/$name" ]] && { dest="$ROOT/$pkg/.config/$name"; break; }
    done
    [[ -n $dest ]] || { warn "orphelin de l'ancien layout, laissé tel quel: .config/$name"; continue; }
    migrate_into "$entry" "$dest"
  done
  rmdir "$ROOT/.config" 2>/dev/null \
    && say "migration terminée" \
    || warn "il reste des fichiers dans $ROOT/.config — à trier à la main"
}

migrate_flat_layout

# ── liens morts pointant dans le repo ────────────────────────────────────────
# Dès qu'un fichier est renommé ou supprimé côté repo, le lien correspondant
# dans ~ pend dans le vide. stow ne le reprend que s'il est relatif ET sous un
# chemin qu'il visite encore : un lien absolu, ou un dossier plié dont la cible
# a disparu (~/.config/bash après le refactor), il le déclare « not owned by
# stow » et avorte TOUT. Un lien mort ne contient rien : le retirer est sûr, et
# ça rend le script auto-réparant après n'importe quel renommage.
prune_dead_repo_links() {
  local l n=0
  while IFS= read -r -d '' l; do
    [[ -e $l ]] && continue                                   # cible vivante
    [[ "$(readlink -m "$l")" == "$ROOT"/* ]] || continue       # pas à nous
    rm -f "$l"; n=$((n + 1))
    warn "lien mort retiré: ${l#"$HOME"/}"
  done < <(
    find "$HOME" -maxdepth 1 -type l -print0 2>/dev/null
    find "$HOME/.config" "$HOME/.local/bin" -maxdepth 4 -type l -print0 2>/dev/null
    find "$HOME/.claude" -maxdepth 3 -type l -print0 2>/dev/null
  )
  [[ $n -gt 0 ]] && say "$n lien(s) mort(s) de l'ancienne config retiré(s)"
  return 0
}

prune_dead_repo_links

# ── sortie d'Orca ────────────────────────────────────────────────────────────
# Orca a été essayé puis retiré du dépôt : c'est l'app Herdr qui multiplexe (voir
# « Multiplexeur » dans le README). Le dépôt ne le pose plus, mais une machine
# qui l'avait le garde, avec ses worktrees et ~500 Mo d'état. Ce bloc l'en sort
# une fois pour toutes, puis ne fait plus rien. Bloc jetable : à supprimer une
# fois les deux machines passées.
#
# Attention au nom : le paquet `orca` (apt comme pacman) est le LECTEUR D'ÉCRAN
# de GNOME, sans rapport. Seuls orca-ide (.deb) et stably-orca (AUR) sont visés.
leave_orca() {
  local ws="$HOME/orca/workspaces" wt repo dest pkg left=0

  # Rien à faire sur une machine qui n'a jamais eu Orca, ou qui en est sortie.
  [[ -d $HOME/.config/orca || -d $HOME/.orca || -d $HOME/orca ]] \
    || have orca-ide || have stably-orca || return 0

  # Orca ouvert : ses terminaux, et ce qui y tourne, mourraient avec lui. -x et
  # non -f : le nom exact du processus, pas une ligne de commande qui citerait
  # « orca-ide » (comme ce script).
  if pgrep -x 'orca-ide|stably-orca' >/dev/null 2>&1; then
    warn "Orca tourne encore — quitte-le (et reprends ses sessions Claude ailleurs), puis relance ./install.sh"
    return 0
  fi

  # Ses worktrees vont là où l'app Herdr range les siens : ~/.herdr/worktrees/<dépôt>/<nom>.
  # `git worktree move` garde le dépôt principal au courant ; un simple mv le perdrait.
  for wt in "$ws"/*/*/; do
    wt="${wt%/}"
    [[ -f $wt/.git ]] || continue                 # pas un worktree git
    repo="${wt%/*}"; repo="${repo##*/}"
    dest="$HOME/.herdr/worktrees/$repo/${wt##*/}"
    if [[ -e $dest ]]; then
      warn "worktree laissé en place, $dest existe déjà : ${wt#"$HOME"/}"
      continue
    fi
    mkdir -p "${dest%/*}"
    if git -C "$wt" worktree move "$wt" "$dest"; then
      say "worktree déplacé: ${wt#"$HOME"/} -> ${dest#"$HOME"/}"
    else
      warn "worktree non déplacé : ${wt#"$HOME"/}"
    fi
  done

  # Les dossiers de travail ne partent que vides : ce qui y reste est à toi.
  rmdir "$ws"/.orca-preparing 2>/dev/null || true
  rmdir "$ws"/* "$ws" "$HOME/orca" 2>/dev/null || true
  if [[ -d $HOME/orca ]]; then
    warn "~/orca n'est pas vide (worktree non déplacé ou fichier à toi) — laissé en place"
    left=1
  fi

  if [[ $DO_PACKAGES -eq 1 ]]; then
    if [[ $PROFILE == popos ]] && dpkg -s orca-ide >/dev/null 2>&1; then
      say "désinstallation d'orca-ide"
      sudo apt-get purge -y orca-ide || warn "orca-ide non désinstallé"
    elif [[ $PROFILE == omarchy ]] && pkg="$(pacman -Qq stably-orca 2>/dev/null)"; then
      # L'AUR le livre aussi en stably-orca-bin. -Q trouve le paquet par ce qu'il
      # fournit, -R seulement par son vrai nom : il faut passer celui que -Qq rend.
      say "désinstallation de $pkg"
      sudo pacman -Rns --noconfirm "$pkg" || warn "$pkg non désinstallé"
    fi
  fi

  # Son état : base de sessions, caches Electron, journaux, mises à jour
  # téléchargées. Les sessions Claude, elles, vivent dans ~/.claude et restent.
  rm -rf "$HOME/.config/orca" "$HOME/.orca" "$HOME/.cache/orca-updater" \
         "$HOME/.cache/orca/appimage"
  rmdir "$HOME/.cache/orca" 2>/dev/null || true
  [[ -L $HOME/.local/bin/orca-ide && ! -e $HOME/.local/bin/orca-ide ]] \
    && rm -f "$HOME/.local/bin/orca-ide"
  [[ $left -eq 0 ]] && say "Orca retiré de cette machine"
  return 0
}

leave_orca

# Les intégrations qu'Orca et herdr TUI avaient posées dans les agents : des
# hooks Codex et un plugin OpenCode. Inertes sans eux (ils testent leurs
# variables et sortent), mais chaque événement lance encore un shell. Hors de
# leave_orca, qui ne tourne que tant qu'Orca est là : ces restes lui survivent.
# On ne retire que ce qui porte leur marque ; un hook à toi reste.
drop_agent_integrations() {
  rm -f "$HOME/.codex/herdr-agent-state.sh"
  rm -rf "$HOME/.config/opencode/plugins/orca-opencode-status.js" \
         "$HOME/.config/opencode/plugins/orca-opencode-status-tui"
  rmdir "$HOME/.config/opencode/plugins" 2>/dev/null || true
  python3 - "$HOME" <<'PY' || warn "restes Orca/herdr non retirés des configs Codex et OpenCode"
import json, os, re, sys
home = sys.argv[1]
mark = ("orca-agent-hook", "herdr-agent-state.sh", "orca-opencode-status")
ours = lambda v: isinstance(v, str) and any(m in v for m in mark)

# Codex : hooks.json, groupe par groupe ; vidé, il part avec ses hashes de
# confiance dans config.toml, qui ne désignent plus rien.
p = os.path.join(home, ".codex/hooks.json")
if os.path.exists(p):
    d = json.load(open(p))
    hooks = {}
    for ev, groups in d.get("hooks", {}).items():
        kept = []
        for g in groups:
            g["hooks"] = [h for h in g.get("hooks", []) if not ours(h.get("command"))]
            if g["hooks"]:
                kept.append(g)
        if kept:
            hooks[ev] = kept
    if hooks:
        d["hooks"] = hooks
        json.dump(d, open(p, "w"), indent=2)
    else:
        os.remove(p)
        c = os.path.join(home, ".codex/config.toml")
        if os.path.exists(c):
            s = open(c).read()
            s = re.sub(r'(?ms)^\[hooks\.state(\.[^\]]*)?\]\n.*?(?=^\[(?!hooks\.state)|\Z)', "", s)
            open(c, "w").write(s.lstrip("\n"))

# OpenCode : la liste de plugins, sous « plugins » ou « plugin » selon la version.
for name in ("cli.json", "tui.json"):
    p = os.path.join(home, ".config/opencode", name)
    if not os.path.isfile(p):
        continue
    d = json.load(open(p))
    changed = False
    for key in ("plugins", "plugin"):
        if isinstance(d.get(key), list):
            kept = [x for x in d[key] if not ours(x)]
            if kept != d[key]:
                changed = True
                if kept:
                    d[key] = kept
                else:
                    del d[key]
    if changed:
        json.dump(d, open(p, "w"), indent=2)
        open(p, "a").write("\n")
PY
}
drop_agent_integrations

# ── mise à l'abri des fichiers qui bloqueraient stow ─────────────────────────
# stow refuse d'écraser un vrai fichier (ex: le ~/.bashrc par défaut de Pop!_OS).
# On déplace ces conflits dans ~/.dotfiles-backup/<horodatage>/ plutôt que de
# les perdre.

# Si un dossier parent de la cible est lui-même un lien vers l'EXTÉRIEUR du
# repo, la cible vit en réalité ailleurs : la déplacer irait modifier
# l'emplacement d'un tiers. On laisse stow signaler le conflit.
# Le lien vers l'intérieur du repo est exempté : c'est le tree-folding normal.
parent_is_foreign_link() {
  local p="${1%/*}"
  while [[ $p == "$HOME"/* ]]; do
    if [[ -L $p ]]; then
      [[ "$(readlink -m "$p" 2>/dev/null || true)" == "$ROOT"/* ]] || return 0
    fi
    p="${p%/*}"
  done
  return 1
}

backup_conflicts() {
  local pkgdir="$1" rel target resolved

  # 1) Les DOSSIERS d'abord. Un vrai dossier ne gêne pas — stow descend dedans.
  # Mais un lien étranger posé là où le paquet a un dossier (~/.config/nvim
  # pointant vers un autre dépôt, par exemple) fait avorter stow exactement
  # comme un fichier en conflit. On l'écarte en premier : les fichiers qu'il
  # contient disparaissent alors du passage suivant.
  while IFS= read -r -d '' src; do
    rel="${src#"$pkgdir"/}"
    target="$HOME/$rel"
    [[ -L $target ]] || continue
    [[ "$(readlink -m "$target" 2>/dev/null || true)" == "$ROOT"/* ]] && continue
    parent_is_foreign_link "$target" && continue
    mkdir -p "$BACKUP/$(dirname "$rel")"
    mv "$target" "$BACKUP/$rel"
    BACKED_UP=1
    warn "sauvegardé (lien de dossier): ~/$rel -> $BACKUP/$rel"
  done < <(find "$pkgdir" -mindepth 1 -type d -print0)

  # 2) puis les fichiers.
  while IFS= read -r -d '' src; do
    rel="${src#"$pkgdir"/}"
    target="$HOME/$rel"
    [[ -e $target || -L $target ]] || continue

    # -m et non -f : -f rend une chaîne VIDE dès qu'un composant intermédiaire
    # manque, ce qui est précisément le cas des liens de l'ancien layout. Avec
    # -f, un lien mort vers le repo tombait dans le filet « vit dans le repo »
    # ci-dessous et n'était jamais nettoyé.
    resolved="$(readlink -m "$target" 2>/dev/null || true)"

    # Déjà posé par un passage précédent. Attention : après tree-folding, le
    # parent est un lien mais $target n'en est pas un — il faut comparer les
    # chemins RÉSOLUS, sinon on déplace le fichier du repo lui-même.
    [[ $resolved == "$(readlink -m "$src")" ]] && continue

    # Lien mort — testé AVANT le filet ci-dessous, sinon les liens morts qui
    # pointent dans le repo y échappent.
    if [[ -L $target && ! -e $target ]]; then rm -f "$target"; continue; fi

    # Filet de sécurité : ne jamais déplacer quoi que ce soit qui vit dans le repo.
    [[ $resolved == "$ROOT"/* ]] && continue

    parent_is_foreign_link "$target" && continue

    # Un lien étranger bloque stow aussi sûrement qu'un vrai fichier, et le
    # laisser passer coûte cher : stow avorte TOUT (« All operations aborted »)
    # alors qu'on a déjà écarté les vrais fichiers — la machine se retrouve
    # sans l'ancienne config ni la nouvelle. C'est ce qu'a produit le lien
    # ~/.config/nvim/lua/plugins/theme.lua posé par Omarchy vers son thème
    # courant. On le sauvegarde comme le reste : `mv` déplace le lien lui-même,
    # pas sa cible, donc rien n'est perdu et le rejouer est trivial.
    mkdir -p "$BACKUP/$(dirname "$rel")"
    mv "$target" "$BACKUP/$rel"
    BACKED_UP=1
    warn "sauvegardé: ~/$rel -> $BACKUP/$rel"
  done < <(find "$pkgdir" -type f -print0)
}

# ── reprise des fichiers que leur application réécrit elle-même ──────────────
# Certaines applications réécrivent leur config toutes seules. Quand elles le
# font en temp + rename — comme cosmic-settings, voir post_popos — le lien posé
# par stow devient un vrai fichier et la synchro s'arrête SANS RIEN DIRE :
# c'est le pire mode de panne, on ne s'en aperçoit qu'en constatant que la
# config ne suit plus. Deux cas connus :
#
#   ~/.claude/settings.json          Claude Code (thème, effort, plugins)
#   ~/.config/omarchy/shell.json     le shell Omarchy, dont le FileView est
#                                    déclaré atomicWrites: true — donc CHAQUE
#                                    réglage de barre (déplacer un widget,
#                                    changer la transparence, `omarchy bar …`)
#                                    remplace le lien, ce n'est pas une
#                                    hypothèse mais le fonctionnement normal
#
# Le témoin est indispensable : sans lui, on ne distingue pas « le lien a été
# écrasé ici » de « ce fichier existait déjà avant qu'on s'en occupe » — et on
# recopierait la config locale par-dessus celle du dépôt.
#
# Un témoin PAR FICHIER, et pas un seul pour la machine. Le témoin global
# répond « stow est déjà passé ici », ce qui n'est pas la question : le jour où
# le dépôt se met à gérer un fichier de plus, celui-ci existe déjà sur la
# machine sans avoir jamais été lié, et un témoin global le ferait reprendre
# au premier passage — la version du dépôt serait écrasée par celle qu'on
# venait justement remplacer. C'est exactement le cas de shell.json, écrit par
# la migration Omarchy 4 avant que ce dépôt ne le connaisse.
STAMPS="$HOME/.claude/.dots-stowed.d"
STAMP="$HOME/.claude/.dots-stowed"          # témoin global, conservé (historique)

stamp_of() { printf '%s/%s' "$STAMPS" "${1//\//%}"; }

# reclaim <chemin sous ~> <chemin dans le dépôt>
reclaim() {
  local live="$HOME/$1" repo="$2"
  [[ -f $repo && -f "$(stamp_of "$1")" ]] || return 0
  [[ -f $live && ! -L $live ]] || return 0       # encore un lien : rien à faire
  cmp -s "$live" "$repo" && return 0
  cp -f "$live" "$repo"
  warn "lien ~/$1 remplacé par un fichier — contenu récupéré dans le dépôt"
}

# Reprise du témoin global pour settings.json, le seul fichier qui était déjà
# suivi avant les témoins par fichier : sans ça, le premier passage après cette
# version perdrait ce que Claude Code y a écrit depuis.
mkdir -p "$STAMPS"
[[ -f $STAMP && ! -e "$(stamp_of .claude/settings.json)" ]] &&
  touch "$(stamp_of .claude/settings.json)"

reclaim .claude/settings.json          "$ROOT/common/.claude/settings.json"
# skillshare réécrit sa config (link, target add…) : même risque qu'au-dessus.
reclaim .config/skillshare/config.yaml "$ROOT/common/.config/skillshare/config.yaml"
# L'app Herdr réécrit settings.json (zoom, thème choisi dans ses réglages) et
# keys.json (raccourcis changés depuis l'app) : même risque.
reclaim .config/herdr-app/settings.json "$ROOT/common/.config/herdr-app/settings.json"
reclaim .config/herdr-app/keys.json     "$ROOT/common/.config/herdr-app/keys.json"
# OpenCode réécrit tui.json quand on choisit un thème avec /theme.
reclaim .config/opencode/tui.json       "$ROOT/common/.config/opencode/tui.json"
# Sous $PROFILE et pas common : sur Pop!_OS le fichier n'existe pas dans le
# dépôt, la garde -f suffit alors à ne rien reprendre d'un homonyme local.
reclaim .config/omarchy/shell.json     "$ROOT/$PROFILE/.config/omarchy/shell.json"
# voxtype réécrit sa config (`voxtype setup model`, la migration de modèles) et
# en garde l'ancienne en config.toml.bak : même risque, même garde -f.
reclaim .config/voxtype/config.toml    "$ROOT/$PROFILE/.config/voxtype/config.toml"

backup_conflicts "$ROOT/common"
backup_conflicts "$ROOT/$PROFILE"

# ── stow ─────────────────────────────────────────────────────────────────────
# Les deux paquets sont stowés en UNE invocation, pas deux. Sinon stow traite
# `common` puis `$PROFILE` séparément et refuse de déplier un dossier posé par
# l'autre passage : « existing target is not owned by stow: .config/ghostty ».
# C'est ce qui bloque dès qu'un profil ajoute un fichier dans un dossier que
# common a déjà plié en un seul lien.
# ~/.ssh doit exister AVANT stow, et en vrai dossier. Sinon stow le plie en un
# lien vers common/.ssh — et le premier ssh-keygen écrit ses clés privées dans
# le dépôt, public. Le créer d'abord force stow à ne lier que `config` dedans.
# Même piège que ~/.config/git, qui est bien un lien : là c'est voulu, ici non.
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
# Même piège pour ~/.config/herdr-app, qui appartient à l'app : plié en lien, il
# recevrait ses layouts, ses mods livrés et son état. Ses sous-dossiers mods/ et
# layouts/ aussi, pour que stow n'y lie que les nôtres, un par un.
mkdir -p "$HOME/.config/herdr-app/mods" "$HOME/.config/herdr-app/layouts"
# Et pour ~/.config/skillshare : plié en lien, la source des skills et son dépôt
# git atterriraient dans les dotfiles. Seul config.yaml y est versionné.
mkdir -p "$HOME/.config/skillshare/skills" "$HOME/.config/skillshare/agents"
# Et pour ~/.config/opencode : skillshare y écrit les skills, OpenCode ses
# plugins et le mot de passe de son service. Seul tui.json est versionné.
mkdir -p "$HOME/.config/opencode"
# Et pour ~/.codex : Codex y range auth.json, ses sessions et ses bases. Plié
# en lien, tout ça partirait dans un dépôt public. Seul AGENTS.md est à nous.
mkdir -p "$HOME/.codex"
# Et pour ~/.config/voxtype : voxtype y laisse config.toml.bak à chaque
# réécriture. Seul config.toml est versionné (profil omarchy).
[[ -f "$ROOT/$PROFILE/.config/voxtype/config.toml" ]] && mkdir -p "$HOME/.config/voxtype"
# Et pour ~/.config/wireplumber : plié en lien, tout fichier qu'un outil y
# dépose (comme le 51-bluetooth.conf qui avait coupé le micro du casque)
# atterrirait dans le dépôt. Seuls nos fichiers de conf.d sont versionnés.
if [[ -d "$ROOT/$PROFILE/.config/wireplumber/wireplumber.conf.d" ]]; then
  mkdir -p "$HOME/.config/wireplumber/wireplumber.conf.d"
fi
# ssh ne crée pas le dossier de sockets du multiplexage et échoue sans bruit.
mkdir -p "$HOME/.ssh/sockets" && chmod 700 "$HOME/.ssh/sockets"

say "stow common + $PROFILE"
if ! stow --dir="$ROOT" --target="$HOME" --restow common "$PROFILE"; then
  # stow avorte tout ou rien : aucun lien n'a été posé ni retiré. Mais
  # backup_conflicts, lui, a déjà écarté ce qui gênait — sans ce message on
  # laisse une machine sans ancienne config ni nouvelle, et sans explication.
  warn "stow a refusé de continuer (conflit ci-dessus) — aucun lien posé."
  [[ $BACKED_UP -eq 1 ]] && warn "les fichiers déjà écartés sont dans $BACKUP"
  warn "règle le conflit puis relance ./install.sh"
  exit 1
fi

# Les liens sont posés : les fichiers gérés par reclaim sont désormais des
# liens à nous, et un vrai fichier à leur place au passage suivant ne pourra
# plus vouloir dire autre chose que « l'application l'a réécrit ».
[[ -d "$ROOT/common/.claude" ]] && touch "$STAMP"
mkdir -p "$STAMPS"
touch "$(stamp_of .claude/settings.json)"
[[ -f "$ROOT/common/.config/skillshare/config.yaml" ]] &&
  touch "$(stamp_of .config/skillshare/config.yaml)"
for f in settings.json keys.json; do
  [[ -f "$ROOT/common/.config/herdr-app/$f" ]] &&
    touch "$(stamp_of ".config/herdr-app/$f")"
done
[[ -f "$ROOT/common/.config/opencode/tui.json" ]] &&
  touch "$(stamp_of .config/opencode/tui.json)"
[[ -f "$ROOT/$PROFILE/.config/omarchy/shell.json" ]] &&
  touch "$(stamp_of .config/omarchy/shell.json)"
[[ -f "$ROOT/$PROFILE/.config/voxtype/config.toml" ]] &&
  touch "$(stamp_of .config/voxtype/config.toml)"

# ── thème ────────────────────────────────────────────────────────────────────
# Le dépôt en porte plusieurs maintenant. Le défaut ne vaut que pour une
# machine neuve : ailleurs on rend CELUI QUI EST ACTIF, sinon ghostty, tmux et
# fzf resteraient dans la palette d'un thème que le bureau n'affiche plus.
DEFAULT_THEME=nurburgreen

our_themes() {
  local d
  for d in "$ROOT"/theme/*/; do
    [[ -f ${d}colors.toml ]] && basename "$d"
  done
}

# Pas de pipeline : `our_themes | grep -q` renverrait 141. grep sort à la
# première correspondance, basename meurt de SIGPIPE, et `set -o pipefail`
# (en tête de ce fichier) propage son 141 — donc TOUT thème sauf le dernier
# dans l'ordre alphabétique était déclaré « pas à nous », en silence.
# Le nom vient de ~/.local/state/omarchy/current/theme.name, écrit par Omarchy,
# et finit collé dans un chemin. On exige un nom de dossier simple : sans ça
# « ../../ailleurs » passait le test -f et faisait rendre un dossier hors du
# dépôt, puis `omarchy theme set` dessus.
is_our_theme() {
  [[ $1 =~ ^[A-Za-z0-9._-]+$ && $1 != .* ]] || return 1
  [[ -f "$ROOT/theme/$1/colors.toml" ]]
}

theme_to_render() {
  local active
  # --theme d'abord : c'est le seul chemin hors Omarchy. `theme.name` n'existe
  # que là-bas, donc sans ce drapeau la machine Pop!_OS était clouée au défaut
  # et ne pouvait pas atteindre le second thème du dépôt.
  if [[ -n $THEME_ARG ]]; then
    if is_our_theme "$THEME_ARG"; then
      printf '%s' "$THEME_ARG"; return
    fi
    echo "install: thème inconnu: $THEME_ARG (dispo: $(our_themes | tr '\n' ' '))" >&2
    exit 1
  fi
  # Sur Omarchy, le bureau fait foi.
  active="$(cat "$HOME/.local/state/omarchy/current/theme.name" 2>/dev/null)"
  if [[ -n $active ]] && is_our_theme "$active"; then
    printf '%s' "$active"; return
  fi
  # Ailleurs, ce que le dernier rendu a laissé. Sans ça, `--theme` ne tenait
  # qu'un passage : la fois suivante sans le drapeau revenait au défaut, et le
  # thème choisi sur Pop!_OS disparaissait sans prévenir.
  local last
  last="$(cat "$HOME/.config/theme/current/.theme-name" 2>/dev/null)"
  if [[ -n $last ]] && is_our_theme "$last"; then
    printf '%s' "$last"; return
  fi
  printf '%s' "$DEFAULT_THEME"
}

THEME="$(theme_to_render)"
say "rendu du thème ($THEME)"
"$ROOT/theme/render.sh" "$THEME" "$HOME/.config/theme/current"

# ── outils ───────────────────────────────────────────────────────────────────
if [[ $DO_PACKAGES -eq 1 ]] && have mise; then
  say "mise install (peut être long au premier passage)"
  mise install -y || warn "certains outils mise ont échoué — relance 'mise install'"
  # `latest` n'est résolu qu'à la première installation : ensuite mise garde la
  # version posée, et les agents prenaient des semaines de retard. Seulement les
  # agents, qui sortent une version par jour ou presque ; le reste (node, go,
  # erlang compilé) ne bouge pas sans qu'on le demande. mise n'installe pas une
  # version publiée depuis moins de 24 h (minimum_release_age) : une version
  # cassée ou piégée a le temps d'être retirée.
  say "mise upgrade des agents"
  mise upgrade claude codex opencode || warn "agents non mis à jour — relance 'mise upgrade claude codex opencode'"
fi
# Le panneau skillshare de l'app Herdr lance `skillshare` hors de tout shell
# interactif, donc sans `mise activate` : il ne cherche que dans ~/.local/bin et
# quelques dossiers fixes. Le shim, lui, marche sans mise dans le PATH.
if [[ -x "$HOME/.local/share/mise/shims/skillshare" ]]; then
  ln -sfn "$HOME/.local/share/mise/shims/skillshare" "$HOME/.local/bin/skillshare"
fi
# La source skillshare a son propre dépôt, privé : seule sa config est ici. Sur
# une machine neuve, son dossier est vide (créé avant stow) et on le clone. SSH,
# donc une touche de YubiKey. Un dossier déjà rempli n'est jamais touché.
SS_SRC="$HOME/.config/skillshare/skills"
if [[ ! -d $SS_SRC/.git && -z "$(ls -A "$SS_SRC" 2>/dev/null)" ]]; then
  say "clone de la source skillshare (touche la YubiKey)"
  git clone -q git@github.com:brieucdlf/skillshare-skills.git "$SS_SRC" \
    || warn "source skillshare non clonée — relance ./install.sh une fois SSH prêt"
fi
# Nos skills (common/.claude/skills) entrent dans la source skillshare par un
# lien, pas par copie : un seul exemplaire, celui du dépôt. Le lien vit dans la
# source et non dans config.yaml, d'où ce rattrapage sur une machine neuve. Claude
# les reçoit déjà par stow ; config.yaml les exclut de sa cible.
# Seulement dans un clone : posé dans le dossier vide d'un clone raté, le lien
# l'aurait rempli et empêché le prochain passage de cloner.
if [[ -x "$HOME/.local/bin/skillshare" && -d $SS_SRC/.git && ! -e "$SS_SRC/_dotfiles" ]]; then
  "$HOME/.local/bin/skillshare" link "$ROOT/common/.claude/skills" --name _dotfiles \
    && "$HOME/.local/bin/skillshare" sync >/dev/null \
    || warn "skills des dotfiles non liés dans skillshare — skillshare link $ROOT/common/.claude/skills --name _dotfiles"
fi

# Codex colore son code avec le thème `base16`, qui reprend les 16 couleurs du
# terminal : il suit donc theme/render.sh comme Claude Code (dark-ansi) et
# OpenCode (system). ~/.codex/config.toml n'est pas versionné, il porte les
# hashes de confiance de chaque machine : on n'y pose que cette clé, et
# seulement si elle manque. Un thème choisi avec /theme est donc respecté.
if [[ -d "$HOME/.codex" ]]; then
  python3 - "$HOME/.codex/config.toml" <<'PY' || warn "thème de Codex non posé — /theme dans codex, puis base16"
import os, re, sys
p = sys.argv[1]
s = open(p).read() if os.path.exists(p) else ""
if re.search(r"(?m)^\[tui\]\s*$", s):
    if not re.search(r"(?ms)^\[tui\][^\[]*^theme\s*=", s):
        s = re.sub(r"(?m)^\[tui\]\s*$", '[tui]\ntheme = "base16"', s, count=1)
else:
    s = s.rstrip("\n") + ('\n\n' if s else '') + '[tui]\ntheme = "base16"\n'
open(p, "w").write(s)
PY
fi

# ── secrets ──────────────────────────────────────────────────────────────────
# Les secrets sont chiffrés dans le repo et ne s'ouvrent qu'avec la YubiKey.
# Non bloquant DÉLIBÉRÉMENT : une machine sans token doit quand même finir son
# install avec un shell fonctionnel — il lui manquera seulement les clés API.
say "secrets"
if [[ -x "$ROOT/common/.local/bin/dots-secrets" ]]; then
  export PATH="$HOME/.local/share/mise/shims:$PATH"
  if "$ROOT/common/.local/bin/dots-secrets" unseal; then
    # Les cibles actuelles vivent sous des dossiers pliés, où un fichier neuf
    # apparaît sans rien faire. Ce restow est là pour le jour où un secret
    # atterrira dans un dossier déplié fichier par fichier (~/.config/zed, par
    # exemple, que Zed remplit de thèmes) : là, stow ne le lie qu'au passage
    # suivant.
    stow --dir="$ROOT" --target="$HOME" --restow common "$PROFILE" || true
  else
    warn "secrets non déchiffrés — branche la YubiKey puis 'dots-secrets unseal'"
  fi
fi

# ── tpm ──────────────────────────────────────────────────────────────────────
TPM="$HOME/.config/tmux/plugins/tpm"
if [[ ! -d $TPM ]]; then
  say "installation de tpm"
  git clone -q https://github.com/tmux-plugins/tpm "$TPM"
  "$TPM/bin/install_plugins" >/dev/null || warn "install des plugins tmux à refaire (prefix + I)"
fi

# ── herdr-t3 ─────────────────────────────────────────────────────────────────
# Le layout herdr-t3 (JinJieBeWater/herdr-t3) : la fenêtre Herdr à la façon de
# T3 Code, Inbox des agents comprise. Pas versionné ici : 4 Mo de mods tiers.
# On les recopie d'un clone figé sur un commit. Le monter, c'est changer
# HERDR_T3_REV après avoir relu le diff amont : ce code tourne dans l'app.
#
# Pas son scripts/update.sh : il remplace keys.json par `mv`, ce qui casserait
# le lien vers le dépôt. Ses raccourcis sont donc déjà dans notre keys.json
# (sections layout:herdr-t3 et mod:*). Et des copies, pas des liens stow :
# l'app ne charge pas les SVG d'un mod à travers un lien.
HERDR_T3_REV=f23efd312e7a49d9a70a60e65e2f9d0e1c6b0ed2
install_herdr_t3() {
  local src="$HOME/.cache/dots/herdr-t3" app="$HOME/.config/herdr-app"
  local layout="$app/layouts/herdr-t3.json" d tmp
  have rsync && have jq || { warn "herdr-t3 demande rsync et jq — layout non installé"; return 0; }
  if [[ ! -d $src/.git ]]; then
    mkdir -p "${src%/*}"
    git clone -q https://github.com/JinJieBeWater/herdr-t3 "$src" \
      || { warn "clone de herdr-t3 échoué — layout non installé"; return 0; }
  fi
  if [[ $(git -C "$src" rev-parse HEAD) != "$HERDR_T3_REV" ]]; then
    { git -C "$src" fetch -q origin "$HERDR_T3_REV" &&
      git -C "$src" checkout -q --detach "$HERDR_T3_REV"; } \
      || { warn "herdr-t3 : commit $HERDR_T3_REV introuvable — layout non mis à jour"; return 0; }
  fi
  # --delete pour que les fichiers retirés en amont partent aussi. Les check*.cjs
  # sont les tests du dépôt, sans usage dans l'app.
  for d in "$src"/mods/t3-*/; do
    rsync -a --delete --exclude gpui-kit.d.ts --exclude jsconfig.json \
      --exclude 'check*.cjs' "$d" "$app/mods/$(basename "$d")/"
  done
  cp "$src/layouts/herdr-t3.svg" "$app/layouts/"
  # Le layout, l'app le réécrit (le menu des thèmes change sa racine `theme`) :
  # posé s'il manque, remplacé seulement quand le commit change, et alors en
  # gardant le thème choisi.
  if [[ ! -f $layout ]]; then
    cp "$src/layouts/herdr-t3.json" "$layout"
  elif [[ $(cat "$src/.git/dots-installed" 2>/dev/null) != "$HERDR_T3_REV" ]]; then
    tmp=$(mktemp "$app/layouts/.herdr-t3.XXXXXX")
    if jq --slurpfile old "$layout" \
         'if $old[0].theme then .theme = $old[0].theme else . end' \
         "$src/layouts/herdr-t3.json" > "$tmp"; then
      mv "$tmp" "$layout"
    else
      rm -f "$tmp"
      warn "herdr-t3 : $layout illisible, gardé tel quel"
    fi
  fi
  # Le bouton micro (mod dictee, voir dots-main) avant les actions de la barre
  # d'onglets. Ajouté ici plutôt qu'à la main : une montée de commit remplace le
  # layout et l'aurait fait disparaître. Rien n'est réécrit s'il y est déjà.
  if [[ -d "$app/mods/dictee" ]] &&
     ! jq -e 'any(.. | objects; .content?.mod? == "dictee")' "$layout" >/dev/null 2>&1; then
    tmp=$(mktemp "$app/layouts/.herdr-t3.XXXXXX")
    if jq '(.. | objects | select(.id? == "tabs-row") | .children) |=
             ((map(.id) | index("actions")) as $i
              | if $i then .[0:$i] + [{id: "dictee", type: "block", size: {px: 32},
                  content: {mod: "dictee", props: {bare: true}}}] + .[$i:] else . end)' \
         "$layout" > "$tmp"; then
      mv "$tmp" "$layout"
    else
      rm -f "$tmp"
      warn "herdr-t3 : bouton micro non ajouté"
    fi
  fi
  printf '%s\n' "$HERDR_T3_REV" > "$src/.git/dots-installed"
  say "layout herdr-t3 à jour (${HERDR_T3_REV:0:7}) — ctrl-shift-l pour y passer"
}
# Seulement là où l'app est installée : ailleurs, ces mods ne serviraient à rien.
if [[ -x "$HOME/.local/bin/herdr-app" ]] || have herdr-app; then
  install_herdr_t3
fi

# ── spécifique au profil ─────────────────────────────────────────────────────
post_omarchy() {
  # Le thème reste piloté par le repo ; Omarchy le voit comme un thème normal.
  # Un LIEN et pas une copie, et ça compte doublement depuis Omarchy 4 : le
  # sélecteur refuse le Lua, les configs de terminal et vscode.json d'un thème
  # « installé », qu'il reconnaît à son dossier .git. Un lien vers un dossier à
  # soi n'est pas un thème installé — il n'est bridé sur rien.
  local name dst
  mkdir -p "$HOME/.config/omarchy/themes"
  while read -r name; do
    dst="$HOME/.config/omarchy/themes/$name"
    # -n ne protège que d'un LIEN vers un dossier. Sur un VRAI dossier (copie
    # d'une install à la main, `omarchy theme install`, reste de migration),
    # `ln -sfn` réussit en créant themes/<nom>/<nom> à l'intérieur, et le
    # sélecteur voit un thème cassé qu'aucun passage suivant ne répare.
    if [[ -d $dst && ! -L $dst ]]; then
      mkdir -p "$BACKUP/omarchy-themes"
      mv "$dst" "$BACKUP/omarchy-themes/$name"
      BACKED_UP=1
      warn "sauvegardé: dossier ~/.config/omarchy/themes/$name -> $BACKUP/omarchy-themes/$name"
    fi
    ln -sfn "$ROOT/theme/$name" "$dst"
  done < <(our_themes)
  say "thèmes liés dans le sélecteur Omarchy : $(our_themes | tr '\n' ' ')"

  # Un thème peut nommer un thème d'icônes que la machine n'a pas : kreide
  # demande Nordzy-yellow-dark, qui n'est ni dans le dépôt ni installé par
  # quoi que ce soit ici, alors que le Yaru-sage de nurburgreen vient de la
  # distribution. Sans ce contrôle, la bascule se fait et les icônes changent
  # pour autre chose, sans un mot.
  local icons
  while read -r name; do
    [[ -f "$ROOT/theme/$name/icons.theme" ]] || continue
    icons="$(tr -d '[:space:]' <"$ROOT/theme/$name/icons.theme")"
    [[ -n $icons ]] || continue
    [[ -d "/usr/share/icons/$icons" || -d "$HOME/.local/share/icons/$icons" || -d "$HOME/.icons/$icons" ]] ||
      warn "thème d'icônes absent pour $name : $icons (ni /usr/share/icons ni ~/.local/share/icons)"
  done < <(our_themes)

  # Les plugins déclarés dans shell.json vivent dans des dépôts à part et ne
  # sont PAS installés d'ici — écrire dans ~/.config/omarchy/plugins/ recharge
  # tous les plugins du shell à chaud, y compris le verrouillage, ce qu'un
  # script d'install n'a rien à faire de déclencher. On se contente donc de
  # dire ce qui manque : sans ça, un shell.json qui nomme un plugin absent et
  # un raccourci qui pointe dans le vide ne se voient qu'à l'usage.
  local shelljson="$ROOT/$PROFILE/.config/omarchy/shell.json" pid
  if [[ -f $shelljson ]] && have jq; then
    while read -r pid; do
      [[ -n $pid ]] || continue
      [[ -d "$HOME/.config/omarchy/plugins/$pid" ]] ||
        warn "plugin déclaré dans shell.json mais absent : $pid (attendu dans ~/.config/omarchy/plugins/$pid)"
    done < <(jq -r '.plugins[]?.id // empty' "$shelljson" 2>/dev/null)
  fi

  have omarchy || return 0

  # `theme set` et pas `restart shell` : depuis la v4, les fichiers que lisent
  # Hyprland, la barre et le verrouillage ne sont plus dans le thème, ils en
  # sont DÉRIVÉS — colors.toml + les gabarits de default/themed/ (et les nôtres
  # dans ~/.config/omarchy/themed/) sont rendus au moment du `theme set`, dans
  # ~/.local/state/omarchy/current/theme. Redémarrer le shell sans repasser par
  # là lui ferait relire les fichiers de la fois d'avant.
  local active
  active="$(cat "$HOME/.local/state/omarchy/current/theme.name" 2>/dev/null)"
  if [[ -n $active ]] && is_our_theme "$active"; then
    omarchy theme set "$active" &>/dev/null || warn "omarchy theme set $active a échoué"
  else
    say "thème courant (${active:-aucun}) hors du dépôt — pas réappliqué ; 'omarchy theme set $DEFAULT_THEME' pour basculer"
  fi
}

# Le fond d'écran n'appartient pas au thème COSMIC : le schéma .ron n'a aucun
# champ pour lui, cosmic-bg a sa propre configuration à côté. On n'y pose donc
# pas une image mais le DOSSIER rendu — ~/.config/theme/current/backgrounds est
# un lien vers theme/<actif>/backgrounds, et le fond suit alors le thème sans
# qu'on repasse jamais par ici. cosmic-bg accepte un dossier : c'est ce qui
# alimente son diaporama.
#
# Chirurgical, et pas un remplacement du fichier : cosmic-bg y range aussi le
# cadrage, la rotation et le filtre, réglés depuis l'interface. On ne réécrit
# que `source`, et seulement s'il ne pointe pas déjà au bon endroit — sans ce
# test, chaque install réécrirait un fichier que cosmic-bg surveille, pour rien.
setup_cosmic_background() {
  local dir="$HOME/.config/cosmic/com.system76.CosmicBackground/v1"
  local f="$dir/all" want="$HOME/.config/theme/current/backgrounds"

  # Le lien est posé par theme/render.sh, et seulement si le thème a des fonds.
  [[ -e $want ]] || return 0

  if [[ ! -f $f ]]; then
    # Jamais lancé cosmic-settings sur cette machine : on écrit le fichier
    # entier. Les valeurs hors `source` sont celles de COSMIC.
    mkdir -p "$dir"
    cat >"$f" <<RON
(
    output: "all",
    source: Path("$want"),
    filter_by_theme: true,
    rotation_frequency: 300,
    filter_method: Lanczos,
    scaling_mode: Zoom,
    sampling_method: Alphanumeric,
)
RON
    printf 'true' >"$dir/same-on-all"
    say "fond d'écran COSMIC réglé sur le dossier du thème"
    return 0
  fi

  grep -qF "Path(\"$want\")" "$f" && return 0

  # `same-on-all` à false : COSMIC range alors un fichier par sortie, et ce
  # `all` ne pilote plus rien. On le corrige quand même — il redeviendra la
  # source dès que l'utilisateur repassera en fond unique — mais on le dit.
  [[ -f "$dir/same-on-all" && $(cat "$dir/same-on-all") != true ]] &&
    warn "fond d'écran par sortie (same-on-all=false) — seul 'all' est réglé ici"

  sed -i "s|source: Path(\"[^\"]*\")|source: Path(\"$want\")|" "$f" ||
    { warn "fond d'écran COSMIC non réglé — $f laissé tel quel"; return 0; }
  say "fond d'écran COSMIC réglé sur le dossier du thème"
}

post_popos() {
  # COSMIC lui-même (raccourcis, panel, dock) n'est pas géré ici — par choix.
  # Seul le thème est fourni, pour que le desktop soit dans la même palette que
  # le terminal.
  local src="$HOME/.config/theme/current/cosmic-$THEME-dark.ron"
  if [[ -f $src ]]; then
    mkdir -p "$HOME/.local/share/cosmic-themes"
    cp -f "$src" "$HOME/.local/share/cosmic-themes/"
    say "thème COSMIC disponible : $src"
    say "  à importer via Réglages > Apparence > Importer un thème"
  fi

  setup_cosmic_background

  # Polices. Elles ne font pas partie du thème : le schéma .ron n'a aucun champ
  # de typo, COSMIC les range dans com.system76.CosmicTk.
  # On copie plutôt qu'on ne symlink : cosmic-settings réécrit ces fichiers de
  # façon atomique (temp + rename), ce qui remplacerait un lien par un fichier.
  local tk_src="$ROOT/theme/cosmic/tk" tk_dst="$HOME/.config/cosmic/com.system76.CosmicTk/v1"
  if [[ -d $tk_src && -d $tk_dst ]]; then
    cp -f "$tk_src"/* "$tk_dst"/
    say "polices COSMIC posées (interface + monospace)"
  fi

  # Override ghostty : copié et non stowé, voir popos/.stow-local-ignore.
  local gs="$ROOT/popos/.config/ghostty/local.conf"
  if [[ -f $gs ]]; then
    cp -f "$gs" "$HOME/.config/ghostty/local.conf"
    say "override ghostty posé (opacité sans blur COSMIC)"
  fi

  # Signal stocke ses clés en CLAIR par défaut (les backends chiffrés ont eu des
  # bugs de corruption) et repose la question à chaque démarrage. gnome-libsecret
  # fonctionne ici parce que gnome-keyring-daemon tourne sous COSMIC et que le
  # manifeste du flatpak accorde déjà org.freedesktop.secrets=talk.
  # --user est indispensable : l'install est en user, un override système
  # n'aurait aucun effet (et demanderait root pour rien).
  if have flatpak && flatpak info org.signal.Signal &>/dev/null; then
    flatpak override --user --env=SIGNAL_PASSWORD_STORE=gnome-libsecret org.signal.Signal
    say "Signal : clés dans le trousseau (gnome-libsecret)"
  fi
}

"post_$PROFILE"

say "terminé. Ouvre un nouveau terminal (ou 'exec bash') pour recharger le shell."
[[ $BACKED_UP -eq 1 ]] && warn "des fichiers ont été sauvegardés dans $BACKUP"
exit 0
