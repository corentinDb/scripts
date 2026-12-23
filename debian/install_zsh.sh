#!/bin/bash

# =============================================================================
# Script d'installation et configuration automatique de Zsh + Oh-My-Zsh
# Pour Debian et dérivés (Ubuntu, Mint, etc.)
#
# À lancer par root ou par un utilisateur avec sudo. La configuration est
# appliquée au compte qui exécute le script ("sudo ./install-zsh.sh" configure
# donc root). Le script peut être relancé : il met à jour Oh-My-Zsh et réécrit
# le .zshrc (l'ancien est sauvegardé s'il diffère).
# =============================================================================

# =============================================================================
# LOAD utils.sh
# =============================================================================

TEMP_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$TEMP_DIR"' EXIT

# Charger les fonctions et configurations communes
echo "Téléchargement des utilitaires..."
curl -fsSL "https://dlbgd.fr/scripts/utils.sh" -o "$TEMP_DIR/utils.sh" || {
    echo "Erreur: Impossible de télécharger utils.sh"
    exit 1
}
source "$TEMP_DIR/utils.sh"

declare -F root_or_sudo_preflight_checks > /dev/null || {
    echo "Erreur: la version de utils.sh en ligne est trop ancienne pour ce script" >&2
    exit 1
}

# =============================================================================
# CONFIGURATION
# =============================================================================

# Version de fzf installée depuis les releases GitHub
FZF_VERSION="0.76.0"

# Paquets système
PACKAGES=(
    zsh
    git
    locales
    btop
    tree
    vim
    jq
    bat
    xsel
)

# Dépendances du script, de l'alias fz ("file") et des pages man ("man-db")
DEPENDENCIES=(
    curl
    ca-certificates
    file
    man-db
)

OMZ_REPO="https://github.com/ohmyzsh/ohmyzsh.git"
HIGHLIGHT_REPO="https://github.com/zsh-users/zsh-syntax-highlighting.git"

# =============================================================================
# FONCTIONS
# =============================================================================

install_packages() {
    header "Installation des paquets système"

    # Sans interaction : un fichier de configuration déjà modifié est conservé
    as_root env DEBIAN_FRONTEND=noninteractive \
        apt-get install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        "${PACKAGES[@]}" "${DEPENDENCIES[@]}" \
        || error_exit "L'installation des paquets a échoué"

    success "Paquets installés"
}

generate_locale() {
    header "Génération de la locale $PREF_LANG"

    local pattern="${PREF_LANG//./\\.}[[:space:]]+UTF-8"

    # Décommenter la ligne dans /etc/locale.gen, ou l'ajouter si elle est absente
    as_root sed -i -E "s/^#[[:space:]]*(${pattern})/\1/" /etc/locale.gen
    if ! grep -qE "^${pattern}" /etc/locale.gen; then
        echo "$PREF_LANG UTF-8" | as_root tee -a /etc/locale.gen > /dev/null
    fi

    as_root locale-gen || error_exit "La génération des locales a échoué"

    # "locale -a" affiche fr_FR.utf8 pour fr_FR.UTF-8
    locale -a | grep -ix "${PREF_LANG%.*}\.utf-\?8" > /dev/null \
        || error_exit "La locale $PREF_LANG n'a pas été générée"

    success "Locale $PREF_LANG disponible"
}

install_fzf() {
    header "Installation de fzf $FZF_VERSION"

    local bin_dir="/usr/local/bin"
    local man_dir="/usr/local/share/man/man1"
    # Fichiers du dépôt absents de l'archive de la release
    local scripts=(fzf-preview.sh fzf-tmux)
    local man_pages=(fzf.1 fzf-tmux.1)

    # Rien à faire si la bonne version et tous les fichiers sont présents
    local file missing=false
    for file in "$bin_dir/fzf" "${scripts[@]/#/$bin_dir/}" "${man_pages[@]/#/$man_dir/}"; do
        [ -f "$file" ] || missing=true
    done
    if [ "$missing" = false ] && [ "$("$bin_dir/fzf" --version | cut -d' ' -f1)" = "$FZF_VERSION" ]; then
        success "fzf $FZF_VERSION est déjà installé"
        return
    fi

    local arch
    case "$(uname -m)" in
        x86_64)        arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l)        arch="armv7" ;;
        *)             error_exit "Architecture non prise en charge : $(uname -m)" ;;
    esac

    local archive="fzf-${FZF_VERSION}-linux_${arch}.tar.gz"
    local release="https://github.com/junegunn/fzf/releases/download/v${FZF_VERSION}"

    info "Téléchargement de $archive..."
    curl -fsSL "$release/$archive" -o "$TEMP_DIR/$archive" \
        || error_exit "Téléchargement de fzf impossible"
    curl -fsSL "$release/fzf_${FZF_VERSION}_checksums.txt" -o "$TEMP_DIR/checksums.txt" \
        || error_exit "Téléchargement des sommes de contrôle impossible"

    (cd "$TEMP_DIR" && grep " ${archive}\$" checksums.txt | sha256sum -c -) \
        || error_exit "Somme de contrôle de fzf incorrecte"

    tar -xzf "$TEMP_DIR/$archive" -C "$TEMP_DIR" fzf \
        || error_exit "Extraction de fzf impossible"

    # Scripts (dossier bin/) et pages man (dossier man/man1/) à la même version
    local raw="https://raw.githubusercontent.com/junegunn/fzf/v${FZF_VERSION}"
    for file in "${scripts[@]}"; do
        curl -fsSL "$raw/bin/$file" -o "$TEMP_DIR/$file" \
            || error_exit "Téléchargement de $file impossible"
    done
    for file in "${man_pages[@]}"; do
        curl -fsSL "$raw/man/man1/$file" -o "$TEMP_DIR/$file" \
            || error_exit "Téléchargement de $file impossible"
    done

    as_root install -d -m 755 "$man_dir" || error_exit "Création de $man_dir impossible"
    for file in fzf "${scripts[@]}"; do
        as_root install -m 755 "$TEMP_DIR/$file" "$bin_dir/" \
            || error_exit "Installation de $file impossible"
    done
    for file in "${man_pages[@]}"; do
        as_root install -m 644 "$TEMP_DIR/$file" "$man_dir/" \
            || error_exit "Installation de $file impossible"
    done

    success "fzf $FZF_VERSION, fzf-tmux et les pages man installés"
}

# Clone un dépôt, ou le met à jour s'il est déjà cloné
clone_or_update() {
    local repo="$1" dir="$2"

    # Sous-shell : umask pour éviter l'alerte "insecure directories" de zsh
    (
        umask g-w,o-w
        if [ -d "$dir/.git" ]; then
            info "Mise à jour de $dir..."
            git -C "$dir" pull --ff-only --quiet
        else
            if [ -e "$dir" ]; then
                mv "$dir" "$dir.backup.$(date +%Y%m%d-%H%M%S)"
            fi
            info "Clonage de $repo..."
            git clone --depth=1 --quiet "$repo" "$dir"
        fi
    ) || error_exit "Impossible d'installer ou de mettre à jour $dir"
}

install_omz() {
    header "Installation de Oh-My-Zsh"

    clone_or_update "$OMZ_REPO" "$HOME/.oh-my-zsh"
    clone_or_update "$HIGHLIGHT_REPO" "$HOME/.oh-my-zsh/custom/plugins/zsh-syntax-highlighting"

    success "Oh-My-Zsh et zsh-syntax-highlighting installés"
}

write_zshrc() {
    header "Écriture du .zshrc"

    cat > "$TEMP_DIR/zshrc.template" << 'EOF'
# Managed by install-zsh.sh
# ~/.zshrc generated by this script: it is replaced on the next run.

# ===== Environment (before Oh My Zsh) =====
# sbin last: highlighting and completion of commands run through sudo.
export PATH="$PATH:$HOME/bin:$HOME/.local/bin"
export LESS="-R -M -i"
export HISTSIZE="10000"
export LANGUAGE="@PREF_LANG@"
export EDITOR="vim"
export FZF_ALT_C_OPTS="--preview 'tree -C {}'"
export HIST_STAMPS="yyyy-mm-dd"
export LANG="@PREF_LANG@"
export FZF_CTRL_R_OPTS="--bind 'ctrl-y:execute-silent(echo -n {2..} | xsel --clipboard)+abort' --color header:italic --header 'Press CTRL-Y to copy command into clipboard'"
export SAVEHIST="10000"
export ZSH="$HOME/.oh-my-zsh"
export ZSH_COMPDUMP="$ZSH/cache/.zcompdump-$HOST"
export FZF_CTRL_T_OPTS="--preview 'batcat -n --color=always {}' --bind 'ctrl-/:change-preview-window(down|hidden|)'"
export VISUAL="vim"
export PAGER="less"
export LC_ALL="@PREF_LANG@"
export FZF_DEFAULT_OPTS="--walker-skip .git,node_modules,target,.idea,.claude"
export TIMEFMT=$'%J\n%U user\n%S system\n%P cpu\n%*E total'

# ===== Oh My Zsh =====
ZSH_THEME="candy"
# No self-update: Oh My Zsh is only updated by running install-zsh.sh again.
zstyle ':omz:update' mode disabled
plugins=(sudo colored-man-pages extract docker docker-compose ssh fzf nvm zsh-syntax-highlighting history-substring-search)
source "$ZSH/oh-my-zsh.sh"

# ===== Options =====
# Historique optimisé
setopt HIST_REDUCE_BLANKS
setopt HIST_SAVE_NO_DUPS
setopt PUSHD_SILENT
setopt EXTENDED_GLOB
setopt NO_CLOBBER

# ===== Aliases ls =====
alias ls='ls --color=tty'
alias l='ls -lhF'
alias lt='l -tr'
alias ld='l -d .*'
alias ll='l -a'
alias llt='ll -tr'

# ===== Aliases recherche =====
alias grep='grep --color'
alias sgrep='grep -R -n -H -C 5 --exclude-dir={.bzr,CVS,.git,.hg,.svn,.idea,.tox,.venv,venv} '
(( $+commands[fd] )) || alias fd='find . -type d -name'
alias ff='find . -type f -name'

# ===== Aliases adminsys =====
alias dud='du -d 1 -h'
(( $+commands[duf] )) || alias duf='du -sh *'
alias rm='rm -I'
alias cp='cp -i'
alias mv='mv -i'

# ===== Aliases utiles =====
alias df='df -h'
alias free='free -h'
alias mkdir='mkdir -pv'
alias wget='wget -c'
alias h='history'
alias hgrep="fc -El 0 | grep"
alias sudo='sudo '

# ===== Aliases bat =====
alias bat="batcat"
alias bcat='bat --paging=never'
alias bathelp='bat --plain --language=help'
bhelp() {
    "$@" --help 2>&1 | bathelp
}
batdiff() {
    git diff --name-only --relative --diff-filter=d -z | xargs -0 batcat --diff
}

# ===== Aliases fzf =====
alias fz='fzf --style full \
    --border --padding 1,2 \
    --border-label " Demo " --input-label " Input " --header-label " File Type " \
    --preview "fzf-preview.sh {}" \
    --bind "result:transform-list-label:
        if [[ -z \$FZF_QUERY ]]; then
          echo \" \$FZF_MATCH_COUNT items \"
        else
          echo \" \$FZF_MATCH_COUNT matches for [\$FZF_QUERY] \"
        fi
        " \
    --bind "focus:transform-preview-label:[[ -n {} ]] && printf \" Previewing [%s] \" {}" \
    --bind "focus:+transform-header:file --brief {} || echo \"No file selected\"" \
    --bind "ctrl-r:change-list-label( Reloading the list )+reload(sleep 2; git ls-files)" \
    --color "border:#aaaaaa,label:#cccccc" \
    --color "preview-border:#9999cc,preview-label:#ccccff" \
    --color "list-border:#669966,list-label:#99cc99" \
    --color "input-border:#996666,input-label:#ffcccc" \
    --color "header-border:#6699cc,header-label:#99ccff"'
EOF

    sed "s/@PREF_LANG@/$PREF_LANG/g" "$TEMP_DIR/zshrc.template" > "$TEMP_DIR/zshrc"

    local zshrc="$HOME/.zshrc"
    if [ -f "$zshrc" ] && cmp -s "$TEMP_DIR/zshrc" "$zshrc"; then
        success ".zshrc déjà à jour"
        return
    fi

    if [ -e "$zshrc" ]; then
        local backup="$zshrc.backup.$(date +%Y%m%d-%H%M%S)"
        cp -p "$zshrc" "$backup" || error_exit "Sauvegarde de .zshrc impossible"
        info "Ancien .zshrc sauvegardé : $backup"
    fi

    cp "$TEMP_DIR/zshrc" "$zshrc" || error_exit "Écriture de .zshrc impossible"
    success ".zshrc écrit"
}

set_default_shell() {
    header "Configuration du shell par défaut"

    local zsh_path current_shell
    zsh_path=$(command -v zsh)
    current_shell=$(getent passwd "$TARGET_USER" | cut -d: -f7)

    if [ "${current_shell##*/}" = "zsh" ]; then
        success "Zsh est déjà le shell par défaut"
    elif as_root chsh -s "$zsh_path" "$TARGET_USER"; then
        success "Shell par défaut changé (effectif à la prochaine connexion)"
    else
        warn "Impossible de changer le shell. Commande manuelle : chsh -s $zsh_path"
    fi
}

main() {
    header "Vérifications préliminaires"

    # Compte à configurer. HOME est relu dans passwd car certains sudo
    # (Ubuntu) conservent le HOME de l'utilisateur appelant.
    TARGET_USER=$(id -un)
    HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
    export HOME

    info "Compte configuré : $TARGET_USER ($HOME)"
    if [ "$EUID" -eq 0 ] && [ "${SUDO_USER:-root}" != "root" ]; then
        warn "Lancé avec sudo : c'est root qui sera configuré, pas $SUDO_USER"
    fi

    root_or_sudo_preflight_checks
    success "Vérifications OK"

    install_packages
    generate_locale
    install_fzf
    install_omz
    write_zshrc
    set_default_shell

    echo ""
    success "Installation terminée ! Zsh et Oh-My-Zsh sont configurés."
    echo ""

    # Lancer zsh si un terminal est disponible (fonctionne aussi avec curl | bash)
    if [ -t 1 ] && { : < /dev/tty; } 2> /dev/null; then
        rm -rf "$TEMP_DIR"
        exec zsh -l < /dev/tty
    fi
}

# Tout est dans main() : le script est lu en entier avant de s'exécuter
main "$@"