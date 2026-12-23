#!/bin/bash

# =============================================================================
# Nettoyage après migration : supprime Homebrew et les restes de l'ancien script
# À lancer APRÈS install-zsh.sh, par root ou par un utilisateur avec sudo.
#
#   --dry-run        affiche ce qui serait fait, sans rien modifier
#   --purge-backups  supprime aussi les sauvegardes .zshrc / .oh-my-zsh
#                    du compte qui exécute le script
#   --yes            ne demande pas de confirmation
#   --force          supprime Homebrew malgré les alertes
# =============================================================================

TEMP_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$TEMP_DIR"' EXIT

echo "Téléchargement des utilitaires..."
curl -fsSL "https://dlbgd.fr/scripts/utils.sh" -o "$TEMP_DIR/utils.sh" || {
    echo "Erreur: Impossible de télécharger utils.sh"
    exit 1
}
source "$TEMP_DIR/utils.sh"

declare -F as_root > /dev/null || {
    echo "Erreur: la version de utils.sh en ligne est trop ancienne pour ce script" >&2
    exit 1
}

BREW_HOME="/home/linuxbrew"
BREW="$BREW_HOME/.linuxbrew/bin/brew"

DRY_RUN=false
PURGE_BACKUPS=false
ASSUME_YES=false
FORCE=false

# Affiche "compte:home" pour chaque compte ayant un répertoire personnel
list_accounts() {
    getent passwd \
        | awk -F: '$1 != "linuxbrew" && $6 != "/" && !seen[$6]++ {print $1 ":" $6}' \
        | while IFS=: read -r user home; do
            if as_root test -d "$home"; then
                echo "$user:$home"
            fi
        done
}

# Lignes actives (hors commentaires) qui utilisent encore Homebrew
find_references() {
    local paths=(
        /etc/profile /etc/profile.d /etc/bash.bashrc /etc/environment /etc/zsh
        /etc/crontab /etc/cron.d /etc/systemd/system /var/spool/cron/crontabs
    )
    local user home file
    while IFS=: read -r user home; do
        for file in .zshenv .zprofile .zshrc .zlogin .profile .bash_profile .bashrc; do
            paths+=("$home/$file")
        done
    done < <(list_accounts)

    as_root grep -rsHnE '^[^#]*linuxbrew' -- "${paths[@]}" || true
}

brew_as_owner() {
    (cd / && as_root runuser -u linuxbrew -- \
        env HOME="$BREW_HOME" HOMEBREW_NO_AUTO_UPDATE=1 "$BREW" "$@")
}

confirm() {
    [ "$ASSUME_YES" = true ] && return 0
    { : < /dev/tty; } 2> /dev/null || return 1
    local response=""
    read -r -p "$1 [o/N] : " response < /dev/tty || return 1
    [[ "${response,,}" =~ ^(o|oui|y|yes)$ ]]
}

# Caches Homebrew et caches de complétion (recréés automatiquement par zsh)
clean_caches() {
    local user home
    while IFS=: read -r user home; do
        as_root runuser -u "$user" -- sh -c \
            'rm -rf "$1/.cache/Homebrew"; rm -f "$1"/.oh-my-zsh/cache/.zcompdump-* "$1"/.zcompdump*' \
            sh "$home" 2> /dev/null || warn "Caches non nettoyés pour $user"
    done < <(list_accounts)
    success "Caches nettoyés"
}

remove_homebrew() {
    header "Suppression de Homebrew"

    local has_user=false
    id linuxbrew &> /dev/null && has_user=true

    if [ "$has_user" = false ] && [ ! -d "$BREW_HOME" ]; then
        success "Homebrew n'est pas présent, rien à supprimer"
        return
    fi

    # userdel -r supprime le home du compte : vérifier que c'est bien celui attendu
    if [ "$has_user" = true ]; then
        local declared_home
        declared_home=$(getent passwd linuxbrew | cut -d: -f6)
        [ "$declared_home" = "$BREW_HOME" ] \
            || error_exit "Le home de linuxbrew est $declared_home, suppression manuelle requise"

        if command -v pgrep > /dev/null && pgrep -u linuxbrew > /dev/null; then
            error_exit "Des processus tournent sous le compte linuxbrew : arrêtez-les d'abord"
        fi
    fi

    local blocked=false

    if [ ! -x /usr/local/bin/fzf ]; then
        warn "Nouveau fzf absent de /usr/local/bin : lancez d'abord install-zsh.sh"
        blocked=true
    fi

    local references
    references=$(find_references)
    if [ -n "$references" ]; then
        warn "Homebrew est encore utilisé par ces fichiers :"
        echo "$references" | sed 's/^/    /'
        blocked=true
    fi

    if [ "$has_user" = true ] && as_root test -x "$BREW"; then
        local leaves casks others
        if leaves=$(brew_as_owner leaves); then
            casks=$(brew_as_owner list --cask 2> /dev/null) || casks=""
            others=$(printf '%s\n%s\n' "$leaves" "$casks" | grep -vE '^$|^(.*/)?fzf$' || true)
            if [ -n "$others" ]; then
                warn "D'autres paquets que fzf ont été installés avec Homebrew :"
                echo "$others" | sed 's/^/    /'
                blocked=true
            fi
        else
            warn "Impossible de lister les paquets Homebrew"
            blocked=true
        fi
    fi

    info "À supprimer : le compte linuxbrew et $BREW_HOME"
    as_root du -sh "$BREW_HOME" 2> /dev/null || true

    if [ "$DRY_RUN" = true ]; then
        if [ "$blocked" = true ]; then
            warn "Simulation : la suppression serait refusée (voir les alertes)"
        else
            success "Simulation : aucune alerte, la suppression est possible"
        fi
        return
    fi

    if [ "$blocked" = true ] && [ "$FORCE" = false ]; then
        error_exit "Suppression annulée. Traitez les alertes, ou relancez avec --force."
    fi

    confirm "Supprimer définitivement Homebrew ?" || error_exit "Suppression annulée"

    if [ "$has_user" = true ]; then
        # Le seul message attendu (boîte mail absente) est sans importance
        as_root userdel -r linuxbrew 2> "$TEMP_DIR/userdel.log" || {
            cat "$TEMP_DIR/userdel.log" >&2
            error_exit "Impossible de supprimer le compte linuxbrew"
        }
    fi
    if [ -d "$BREW_HOME" ]; then
        as_root rm -rf -- "$BREW_HOME" || error_exit "Impossible de supprimer $BREW_HOME"
    fi
    success "Homebrew supprimé"

    clean_caches
}

purge_backups() {
    header "Suppression des sauvegardes de $(id -un)"

    local files
    shopt -s nullglob
    files=(
        "$HOME"/.zshrc.pre-custom.*
        "$HOME"/.zshrc.backup.*
        "$HOME"/.zshrc.pre-oh-my-zsh*
        "$HOME"/.oh-my-zsh.backup.*
    )
    shopt -u nullglob

    if [ "${#files[@]}" -eq 0 ]; then
        success "Aucune sauvegarde à supprimer"
        return
    fi

    printf '    %s\n' "${files[@]}"

    if [ "$DRY_RUN" = true ]; then
        info "Simulation : ${#files[@]} élément(s) seraient supprimés"
    elif confirm "Supprimer ces ${#files[@]} élément(s) ?"; then
        rm -rf -- "${files[@]}"
        success "Sauvegardes supprimées"
    else
        info "Sauvegardes conservées"
    fi
}

main() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --dry-run)       DRY_RUN=true ;;
            --purge-backups) PURGE_BACKUPS=true ;;
            --yes)           ASSUME_YES=true ;;
            --force)         FORCE=true ;;
            *)               error_exit "Option inconnue : $arg" ;;
        esac
    done

    export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
    if [ "$EUID" -ne 0 ] && ! command -v sudo > /dev/null; then
        error_exit "sudo n'est pas installé. Lancez ce script en root."
    fi

    HOME=$(getent passwd "$(id -un)" | cut -d: -f6)
    export HOME

    remove_homebrew
    if [ "$PURGE_BACKUPS" = true ]; then
        purge_backups
    fi
}

main "$@"