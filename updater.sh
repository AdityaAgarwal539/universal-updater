#!/bin/bash
# Compatible with the Bash 3.2 shipped on macOS.
set -o pipefail

usage() {
    cat <<'HELP'
Usage: bash updater.sh [command] [options]

Running without a command starts a full update.

Package commands
  search QUERY       Find packages by name or keyword
  info NAME          Show package details and installed status
  install NAME...    Install one or more packages
  install FILE.AppImage  Copy a local Linux AppImage into ~/AppImages
  list [FILTER]      Show installed packages
  remove NAME...     Remove installed packages by full or partial name

Maintenance commands
  steps              Show available and unavailable update steps
  update             Update software and running Docker Compose projects
  cleanup            Clean supported caches

Help
  help, -h, --help   Show this menu

Package source
  --manager NAME     Choose a manager for search, info, install, list or remove

Preview
  --dry-run          Preview an install, removal, update or cleanup

Update and cleanup
  --only STEP        Run a selected step. Repeat to select more
  --disable STEP     Skip a selected step. Repeat to skip more
  --manager STEP     Run one update or cleanup step
  --show-skipped     Show which steps were skipped

Update only
  --cleanup          Clean each supported cache after its update succeeds
  --retry            Offer to retry a failed step in an interactive terminal
  --check-firmware   Check for firmware updates during the firmware step
  --npm-sudo         Use the system npm for global updates

Update targets
  --compose-file FILE  Limit Docker to one project (repeat for overrides)
  --repo PATH        Update a Git repository
  --conda-env NAME   Update a named Conda environment
  --remote HOST      Run updates on another machine over SSH

Configuration
  --config FILE      Load update settings from a file
  --pre-hook FILE    Run an executable before updates
  --post-hook FILE   Run an executable after updates
HELP
}

error() { printf '%s\n' "$*" >&2; }
has() { command -v "$1" >/dev/null 2>&1; }

run() {
    if (( dry_run )); then
        printf '  %q' "$1"
        shift
        printf ' %q' "$@"
        printf '\n'
    else
        "$@"
    fi
}

as_root() {
    local -a sudo_options
    sudo_options=()
    if [[ $1 == -H ]]; then sudo_options=(-H); shift; fi
    if (( EUID == 0 )); then
        run "$@"
    elif (( dry_run )) || has sudo; then
        run sudo "${sudo_options[@]}" "$@"
    else
        error "Administrator access is required for $1. Install sudo or run as root."
        return 1
    fi
}

as_user() {
    if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
        run sudo -H -u "$SUDO_USER" -- "$@"
    else
        run "$@"
    fi
}

is_appimage() {
    local file=$1 header
    [[ -f $file && ! -L $file && -r $file && $file != *[[:cntrl:]]* ]] || return 1
    header=$(od -An -tx1 -N11 -- "$file") || return 1
    # ELF magic and the type 1 or type 2 AppImage marker at offset eight.
    [[ ${header//[[:space:]]/} == 7f454c46????????41490[12] ]]
}

install_appimages() (
    local file target temp='' name
    local -a names
    names=()
    for file in "$@"; do
        name=${file##*/}
        [[ $name == [[:alnum:]]*.[Aa][Pp][Pp][Ii][Mm][Aa][Gg][Ee] ]] && is_appimage "$file" ||
            { error "Expected a readable local AppImage: $file"; return 1; }
        target=$appimage_dir/$name
        if [[ -e $target || -L $target ]] || contains "$name" "${names[@]}"; then
            error "Already present or duplicated: $target"; return 1
        fi
        names+=("$name")
    done
    run mkdir -p -- "$appimage_dir" || return 1
    trap 'if [[ -n $temp ]]; then rm -f -- "$temp"; fi' EXIT
    for file in "$@"; do
        target=$appimage_dir/${file##*/}
        if (( dry_run )); then
            printf '  Copy %q to %q and make executable\n' "$file" "$target"
            continue
        fi
        temp=$(mktemp "$appimage_dir/.install.XXXXXXXX") || return 1
        cp -- "$file" "$temp" && is_appimage "$temp" && chmod 755 "$temp" &&
            ln -T -- "$temp" "$target" || return 1
        rm -- "$temp" || return 1
        temp=''
        printf 'Installed %s\n' "$target"
    done
)

update_appimages() {
    local file failed=0
    for file in "${appimages[@]}"; do
        if ! run appimageupdatetool --overwrite "$file"; then
            error "Could not update $file. Check its embedded update information."
            failed=1
        fi
    done
    return "$failed"
}

available() {
    if [[ $action == cleanup && $1 == pacman ]]; then has paccache; return; fi
    if [[ $action == cleanup && $1 == pip ]]; then (( EUID != 0 )) && { has pip3 || has pip; }; return; fi
    case "$1" in
        appimage)
            (( EUID != 0 )) || return 1
            if [[ $action == update || $action == steps ]]; then
                (( ${#appimages[@]} )) && has appimageupdatetool
            else
                [[ $manager == appimage ]] || (( ${#appimages[@]} ))
            fi ;;
        apt) has "$apt_cmd" ;;
        aur) [[ -n $aur_helper ]] ;;
        paru|yay|brew)
            has "$1" && { (( EUID != 0 )) || [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; } ;;
        cargo) (( EUID != 0 )) && has cargo && has cargo-install-update ;;
        git) (( EUID != 0 && ${#repos[@]} > 0 )) && has git ;;
        remote) (( EUID != 0 && ${#remotes[@]} > 0 )) && has ssh ;;
        go) (( EUID != 0 )) && has go && [[ $(GOTOOLCHAIN=local go version 2>/dev/null) == "go version "* ]] ;;
        oh-my-zsh) (( EUID != 0 )) && has git && [[ -e ${ZSH:-$HOME/.oh-my-zsh}/.git ]] ;;
        tpm) (( EUID != 0 )) && [[ -x ${TMUX_PLUGIN_MANAGER_PATH:-$HOME/.tmux/plugins}/tpm/bin/update_plugins ]] ;;
        npm) (( EUID != 0 || npm_sudo )) && has npm ;;
        nix|rustup|pipx|uv|conda|pnpm|yarn|bun|gem|dotnet|composer|mise|ccache|gh|code|code-insiders|codium|nvim|vim|emacs|gext|docker|podman|tldr|mas)
            (( EUID != 0 )) && has "$1" ;;
        *) has "$1" ;;
    esac
}

install_manager_available() {
    case "$1" in
        cargo|pip|pip3) (( EUID != 0 )) && has "$1" ;;
        *) available "$1" ;;
    esac
}

zypper_transaction() {
    local status=0
    as_root zypper "$@" || status=$?
    case "$status" in
        102) printf 'zypper finished and recommends a reboot.\n' ;;
        103) error 'zypper was updated. Rerun the command to finish.'; return 1 ;;
        *) return "$status" ;;
    esac
}

install_packages() {
    local manager=$1 package
    shift
    case "$manager" in
        apt) as_root "$apt_cmd" --no-remove install "$@" ;;
        dnf|yum) as_root "$manager" install "$@" ;;
        zypper) zypper_transaction install "$@" ;;
        apk) as_root apk add "$@" ;;
        emerge) as_root emerge --ask "$@" ;;
        pacman) as_root pacman -S --needed "$@" ;;
        aur) as_user "$aur_helper" -S --needed --aur "$@" ;;
        paru|yay) as_user "$manager" -S --needed "$@" ;;
        brew) as_user brew install "$@" ;;
        port) as_root port install "$@" ;;
        mas) run mas install "$@" ;;
        npm) run npm install --global "$@" ;;
        cargo|dotnet)
            for package in "$@"; do
                if [[ $manager == cargo ]]; then run cargo install "$package" || return 1
                else run dotnet tool install --global "$package" || return 1; fi
            done ;;
        gem) run gem install --user-install "$@" ;;
        conda) run conda install "$@" ;;
        composer) run composer global require "$@" ;;
        pip|pip3)
            if [[ -n ${VIRTUAL_ENV:-} ]]; then run "$manager" install "$@"
            else run "$manager" install --user "$@"; fi ;;
        nix)
            if [[ -e ${NIX_PROFILE:-$HOME/.nix-profile}/manifest.nix ]]; then
                run nix-env -f '<nixpkgs>' -iA "$@"
            else
                local -a refs
                refs=()
                for package in "$@"; do refs+=("nixpkgs#$package"); done
                run nix --extra-experimental-features 'nix-command flakes' profile install "${refs[@]}"
            fi ;;
        flatpak|snap)
            for package in "$@"; do
                if [[ $manager == flatpak ]]; then
                    as_user flatpak install "$package" || return 1
                else
                    as_root snap install "$package" || return 1
                fi
            done ;;
    esac
}

# Catalog records are an installable ID and an optional tab-separated display name.
catalog() (
    set -o pipefail
    export LC_ALL=C
    local manager=$1 term=$2 pattern output status=0
    # The input alphabet is validated by main. Quote the remaining ERE operators.
    pattern=${term//./\\.}
    pattern=${pattern//+/\\+}
    case "$manager" in
        apt) apt-cache search "$pattern" | awk '/ - / {print $1}' ;;
        snap) snap find "$term" | awk 'NR>1 && NF>=4 {print $1}' ;;
        flatpak) as_user flatpak search --columns=application:full,name:full "$term" |
            awk '$1 ~ /^[[:alnum:]_-]+[.][[:alnum:]_.-]+[.][[:alnum:]_.-]+$/ {
                id=$1; sub(/^[[:space:]]*[^[:space:]]+[[:space:]]*/, ""); print id "\t" $0
            }' ;;
        brew)
            output=$(as_user brew search "$term" 2>&1) || status=$?
            if (( status )); then
                case "$output" in *'No formulae or casks found for '*|*'No formula or cask found for '*) return 0 ;; esac
                error "$output"; return "$status"
            fi
            printf '%s\n' "$output" | awk '!/^==>/ && NF {for (i=1;i<=NF;i++) print $i}' ;;
        pacman|aur|paru|yay)
            if [[ $manager == aur ]]; then
                output=$(as_user "$aur_helper" -Ssq --aur "$term" 2>&1) || status=$?
            else
                output=$(as_user "$manager" -Ssq "$pattern" 2>&1) || status=$?
            fi
            if (( status == 1 )) && [[ -z $output ]]; then return 0; fi
            (( status == 0 )) || { error "$output"; return "$status"; }
            printf '%s\n' "$output" ;;
        apk) apk search --quiet "*$term*" ;;
        dnf|yum)
            output=$("$manager" -q list "*$term*" 2>&1) || status=$?
            if (( status )); then
                case "$output" in *'No matching Packages to list'*|*'No matching packages to list'*) return 0 ;; esac
                error "$output"; return "$status"
            fi
            printf '%s\n' "$output" | awk -v q="$term" 'NF>=2 && $1 ~ /[.][[:alnum:]_]+$/ {
                id=$1; sub(/[.][^.]+$/, "", id); print (q==$1 ? $1 : id)
            }' ;;
        zypper)
            output=$(zypper --non-interactive search --type package "$term") || status=$?
            (( status == 104 )) && return 0
            (( status == 0 )) || return "$status"
            printf '%s\n' "$output" | awk -F '|' 'NF>=4 {
                gsub(/^ +| +$/, "", $2); gsub(/^ +| +$/, "", $NF); if ($NF=="package") print $2
            }' ;;
        emerge) emerge --color=n --search "$term" | awk '$1=="*" && $2 ~ /\// {print $2}' ;;
        port) port -q search --name --line --glob "*$term*" | awk '{print $1}' ;;
        mas) mas search "$term" | awk '$1 ~ /^[0-9]+$/ {
            id=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); sub(/[[:space:]]+\([^()]*\)[[:space:]]*$/, "")
            print id "\t" $0
        }' ;;
        nix)
            if [[ -e ${NIX_PROFILE:-$HOME/.nix-profile}/manifest.nix ]]; then
                nix-env -f '<nixpkgs>' -qaP ".*$pattern.*" | awk 'NF >= 2 {print $1}'
            else
                nix --extra-experimental-features 'nix-command flakes' search nixpkgs "$pattern" |
                    awk '$1=="*" && $2 ~ /^(legacyPackages|packages)\./ {
                        sub(/^[^.]+\.[^.]+\./, "", $2); print $2
                    }'
            fi ;;
        npm) npm search --parseable --searchlimit=250 -- "$term" | awk -F '\t' 'NF>=2 {print $1}' ;;
        cargo) cargo search --limit 100 -- "$term" | awk '$2=="=" && $3 ~ /^"/ {print $1}' ;;
        gem) gem search --remote "$pattern" | awk '$2 ~ /^\(/ {print $1}' ;;
        composer) composer global search --no-ansi "$term" | awk '$1 ~ /^[[:alnum:]_.-]+\/[[:alnum:]_.-]+$/ {print $1}' ;;
        dotnet) DOTNET_NOLOGO=1 DOTNET_CLI_UI_LANGUAGE=en dotnet tool search "$term" |
            awk '/^[-[:space:]]+$/ {rows=1; next} rows && NF>=3 {print $1}' ;;
        conda) conda search "*$term*" | awk '!/^#/ && NF>=4 && $2 ~ /^[0-9]/ {print $1}' ;;
        pip|pip3)
            # PyPI provides exact lookups through pip, but has no pip keyword-search API.
            [[ $term =~ ^[[:alnum:]][[:alnum:]_.-]*$ ]] || return 0
            output=$(PIP_NO_INPUT=1 "$manager" --disable-pip-version-check index versions "$term" 2>&1) || status=$?
            if (( status )); then
                if [[ $output == *'No matching distribution found'* && $output != *'WARNING:'* ]]; then return 0; fi
                error "$output"; return "$status"
            fi
            printf '%s\n' "$output" | awk '$2 ~ /^\(/ {print $1; exit}' ;;
    esac
)

package_id() { [[ $1 =~ ^([[:alnum:]]|@[[:alnum:]_.-]+/)[[:alnum:]@+._:/-]*$ ]]; }

# Retain catalog keyword and description hits after literal name and ID matches.
rank_matches() {
    LC_ALL=C awk -F '\t' -v term="$1" '
        BEGIN { q=tolower(term) }
        $1 ~ /^([[:alnum:]]|@[[:alnum:]_.-]+\/)[[:alnum:]@+._:\/-]*$/ {
            name=$2; gsub(/[[:cntrl:]]/, "", name); sub(/[[:space:]]+$/, "", name)
            id=tolower($1); title=tolower(name)
            if (id==q || title==q) rank=0
            else if (index(id,q)==1 || index(title,q)==1) rank=1
            else if (index(id,q) || index(title,q)) rank=2
            else rank=3
            print rank "\t" $1 "\t" name
        }'
}

# Return the choice in two variables owned by the caller. Prompts never become package IDs.
choose_package() {
    local term=$1 allow_exact=$2 source source_index rank id name results n i picked_index complete=1
    shift 2
    local -a sources rows ids owners names labels
    sources=("$@")
    rows=(); ids=(); owners=(); names=()
    for (( source_index=0; source_index<${#sources[@]}; source_index++ )); do
        source=${sources[source_index]}
        if (( ${#sources[@]} > 1 )); then printf "Searching %s for '%s'...\n" "$source" "$term" >&2; fi
        if ! results=$(catalog "$source" "$term" | rank_matches "$term"); then
            error "Could not search the $source catalog."
            complete=0; continue
        fi
        while IFS=$'\t' read -r rank id name; do
            [[ -n $id ]] || continue
            rows+=("$rank"$'\t'"$source_index"$'\t'"$id"$'\t'"$name")
        done <<< "$results"
    done
    if (( ${#rows[@]} == 0 )); then
        if (( complete )); then error "No matches for '$term' in ${sources[*]}."
        else error "Search incomplete for '$term'; no results available."; fi
        return 1
    fi
    # Break relevance ties using configured source priority, then package ID.
    results=$(printf '%s\n' "${rows[@]}" | LC_ALL=C sort -u -t $'\t' -k1,1n -k2,2n -k3,3) || return 1
    while IFS=$'\t' read -r rank source_index id name; do
        ids+=("$id"); owners+=("${sources[source_index]}"); names+=("$name")
    done <<< "$results"
    n=${#ids[@]}
    if [[ $action == info && $n == 1 ]]; then
        chosen_id=${ids[0]}; chosen_manager=${owners[0]}; return 0
    fi
    if [[ $action == install && $allow_exact == 1 && $complete == 1 && $n == 1 && ${ids[0]} == "$term" && ${owners[0]} == "${sources[0]}" ]]; then
        chosen_id=${ids[0]}; chosen_manager=${owners[0]}; return 0
    fi
    labels=()
    for (( i=0; i<n; i++ )); do
        labels+=("${ids[i]} [${owners[i]}]")
        if [[ -n ${names[i]} && ${names[i]} != "${ids[i]}" ]]; then labels[i]+="  ${names[i]}"; fi
    done
    pick_row "$term" || return $?
    if [[ $action == install || $action == info ]]; then
        chosen_id=${ids[picked_index]}; chosen_manager=${owners[picked_index]}
    fi
}

# The caller supplies display labels and receives the selected index.
pick_row() {
    local term=$1 start=0 i answer n=${#labels[@]}
    printf "Matches for '%s':\n" "$term"
    # Paginate broad queries without truncating the set of selectable packages.
    while :; do
        for (( i=start; i<n && i<start+20; i++ )); do
            printf '  %d) %s\n' "$((i+1))" "${labels[i]}"
        done
        if [[ $action == search ]]; then
            start=$((start+20)); (( start<n )) && continue
            return 0
        fi
        printf 'Choose a number (Enter or q cancels'
        (( i<n )) && printf ', n shows more'
        printf '): '
        IFS= read -r answer || { error 'No selection received.'; return 1; }
        case "$answer" in
            ''|q|Q|0) return 3 ;;  # The user explicitly cancelled this menu.
            n|N) if (( i<n )); then start=$i; fi; continue ;;
        esac
        if [[ $answer =~ ^[1-9][0-9]{0,7}$ ]] && (( answer<=i )); then
            picked_index=$((answer-1)); return 0
        fi
        error 'Enter one of the displayed numbers.'
    done
}

show_info() {
    local source=$1 id=$2 inventory=$1 matches
    [[ $source != aur ]] || inventory=$aur_helper
    printf 'Package: %s\nSource: %s\n' "$id" "$source"
    if matches=$(installed_records "$inventory" | awk -F '\t' -v s="$source" -v id="$id" '
        {name=$1
         if (s=="flatpak") {split(name,ref,"/"); name=ref[2]}
         if (s=="apt" && index(id,":")==0) sub(/:[^:]+$/,"",name)
         if ((s=="dnf" || s=="yum" || s=="zypper") && name!=id) sub(/[.][^.]+$/,"",name)
         if (s=="emerge" || s=="nix") sub(/-[0-9].*$/,"",name)
         if (tolower(name)==tolower(id) || $1==id)
             print "Installed: yes  " $1 "  " $2 ($3 && $3!="-" ? " (" $3 ")" : "")
        }'); then
        printf '%s\n' "${matches:-Installed: no matching ID in this manager}"
    else
        printf 'Installed: unknown (inventory unavailable)\n'
    fi
    case "$source" in
        apt) apt-cache policy "$id" && apt-cache show "$id" ;;
        aur) as_user "$aur_helper" -Si --aur "$id" ;;
        pacman|paru|yay) as_user "$source" -Si "$id" ;;
        flatpak) as_user flatpak search --columns=application:full,name:full,description:full,version:full,branch:full,remotes:full "$id" |
            awk -F '\t' -v id="$id" '$1==id {print "Name: " $2 "\nDescription: " $3 "\nAvailable version: " $4 "\nBranch: " $5 "\nRemotes: " $6; found=1}
                END {if (!found) exit 1}' ;;
        dnf|yum|zypper|snap|port) "$source" info "$id" ;;
        apk) apk policy "$id" && apk info --description "$id" ;;
        emerge) emerge --color=n --search "^${id#*/}$" ;;
        brew) as_user brew info "$id" ;;
        mas) mas lookup "$id" ;;
        npm) npm view "$id" name version description ;;
        gem) gem info --remote --exact "$id" ;;
        cargo) cargo info "$id" ;;
        conda) conda search --info "$id" ;;
        composer) composer --no-plugins --no-scripts global show --all "$id" ;;
        dotnet) dotnet tool search "$id" --detail ;;
        pip|pip3) "$source" index versions "$id" ;;
        nix) if [[ -e ${NIX_PROFILE:-$HOME/.nix-profile}/manifest.nix ]]; then
                nix-env -f '<nixpkgs>' -qa --description -A "$id"
             else nix --extra-experimental-features 'nix-command flakes' search "nixpkgs#$id" '^'; fi ;;
    esac
}

resolve_name() {
    local term=$1 status=0 answer
    choose_package "$term" 1 "${sources[@]}" || status=$?
    (( status == 3 )) || return "$status"
    if [[ -z $manager ]] && (( ${#registry_sources[@]} )); then
        printf "Search language registries for '%s' (%s)? [y/N] " "$term" "${registry_sources[*]}"
        if IFS= read -r answer; then
            case "$answer" in
                y|Y|[Yy][Ee][Ss])
                    status=0
                    choose_package "$term" 0 "${registry_sources[@]}" || status=$?
                    (( status == 3 )) || return "$status" ;;
            esac
        fi
    fi
    error 'Installation cancelled.'
    return 1
}

resolve_install() {
    local primary=${sources[0]} term chosen_id chosen_manager i start apt_refreshed=0
    local -a ids managers
    ids=(); managers=()
    if [[ $action == install && $primary == apt && ${#sources[@]} == 1 ]]; then
        as_root "$apt_cmd" update || return 1
        apt_refreshed=1
    fi
    for term in "$@"; do
        chosen_id=$term; chosen_manager=$primary
        if (( dry_run )); then
            printf 'Preview assumes the supplied ID "%s". Use search to see catalog matches.\n' "$term"
        elif [[ $action == install && ( $term == */* || $term == *:* ) && ( -n $manager || ${#sources[@]} == 1 ) ]]; then
            : # Pass a qualified native spec through when its destination is known.
        else
            resolve_name "$term" || return 1
        fi
        ids+=("$chosen_id"); managers+=("$chosen_manager")
    done
    [[ $action == search ]] && return 0
    start=0
    while (( start<${#ids[@]} )); do
        i=$((start+1))
        while (( i<${#ids[@]} )) && [[ ${managers[i]} == "${managers[start]}" ]]; do i=$((i+1)); done
        printf 'Installing with %s\n' "${managers[start]}"
        if [[ ${managers[start]} == apt && $apt_refreshed == 0 ]]; then
            as_root "$apt_cmd" update || return 1
            apt_refreshed=1
        fi
        install_packages "${managers[start]}" "${ids[@]:start:i-start}" || return 1
        start=$i
    done
}

# Installed records use four tab-separated fields: native ID, version, scope and title.
# Scopes that affect removal (for example Flatpak installations) travel with the ID.
installed_records() (
    local source=$1 dry_run=0 kind path root spec
    export LC_ALL=C
    case "$source" in
        appimage)
            for path in "${appimages[@]}"; do
                printf '%s\t-\tuser\n' "${path##*/}"
            done ;;
        apt)
            dpkg-query -W -f='${db:Status-Status}\t${binary:Package}\t${Version}\n' |
                awk -F '\t' '$1=="installed" {print $2 "\t" $3}' ;;
        pacman|paru|yay)
            if [[ $manager == aur ]]; then
                local foreign status=0
                foreign=$("$source" -Qm 2>&1) || status=$?
                if (( status == 1 )) && [[ -z $foreign ]]; then return 0; fi
                (( status == 0 )) || { error "$foreign"; return "$status"; }
                printf '%s\n' "$foreign" | awk 'NF==2 {print $1 "\t" $2 "\tforeign"}'
            else
                "$source" -Q | awk 'NF==2 {print $1 "\t" $2}'
            fi ;;
        dnf|yum|zypper)
            rpm -qa --qf '%{NAME}.%{ARCH}\t%{VERSION}-%{RELEASE}\n' ;;
        apk) apk info ;;
        emerge)
            root=$(portageq envvar ROOT) || return 1
            local vdb=${root%/}/var/db/pkg category
            [[ -d $vdb && -r $vdb && -x $vdb ]] || return 1
            for path in "$vdb"/*/*/PF; do
                [[ -f $path ]] || continue
                IFS= read -r spec < "$path" || return 1
                category=${path%/*/*}; printf '%s/%s\n' "${category##*/}" "$spec"
            done ;;
        flatpak)
            for kind in app runtime; do
                as_user flatpak list "--$kind" --all --columns=application:full,arch:full,branch:full,installation:full,version:full,name:full |
                    awk -F '\t' -v k="$kind" '$1 ~ /[.]/ && $2!="" && $3!="" && $4!="" {
                        print k "/" $1 "/" $2 "/" $3 "\t" $5 "\t" $4 "\t" $6
                    }' || return 1
            done ;;
        snap) snap list | awk 'NR>1 && NF>=3 {print $1 "\t" $2}' ;;
        brew)
            for kind in formula cask; do
                as_user brew list "--$kind" --versions | awk -v k="$kind" 'NF>=2 {
                    id=$1; sub(/^[^ ]+ +/,""); print id "\t" $0 "\t" k
                }' || return 1
            done ;;
        port) port installed | awk '$2 ~ /^@/ {print $1 "\t" substr($2,2) "\t" ($3=="(active)" ? "active" : "inactive")}' ;;
        mas) mas list | awk '$1 ~ /^[0-9]+$/ {
                id=$1; ver=$NF; gsub(/^[()]|[()]$/,"",ver)
                sub(/^[[:space:]]*[0-9]+[[:space:]]+/,""); sub(/[[:space:]]+\([^()]*\)[[:space:]]*$/,"")
                print id "\t" ver "\t-\t" $0
            }' ;;
        nix)
            if [[ -e ${NIX_PROFILE:-$HOME/.nix-profile}/manifest.nix ]]; then
                nix-env -q
            else
                nix --extra-experimental-features 'nix-command flakes' profile list |
                    awk '/^Name:/ {print $2} /^[0-9]+ / && $NF ~ /^\/nix\/store\// {
                        name=$NF; sub(/^.*\/[^-]+-/,"",name); print name "\t-\t" $NF
                    }'
            fi ;;
        npm)
            root=$(npm root --global) || return 1
            [[ -d $root ]] || return 0
            npm ls --global --depth=0 --color=false --unicode=false |
                awk '$1=="+--" || $1==sprintf("%c--",96) {
                    id=$2; sub(/@[^@]*$/,"",id); print id "\t" substr($2,length(id)+2) "\tglobal"
                }' ;;
        cargo) cargo install --list | awk '/^[^[:space:]]+ v[0-9]/ {
                sub(/^v/,"",$2); sub(/:$/,"",$2); print $1 "\t" $2
            }' ;;
        gem) gem list --local | awk '$2 ~ /^\(/ {
                id=$1; sub(/^[^ ]+ \(/,""); sub(/\)$/,""); print id "\t" $0
            }' ;;
        composer) composer global show --direct --no-ansi | awk '$1 ~ /\// && NF>=2 {print $1 "\t" $2 "\tglobal"}' ;;
        dotnet) DOTNET_NOLOGO=1 DOTNET_CLI_UI_LANGUAGE=en dotnet tool list --global |
            awk '/^[-[:space:]]+$/ {rows=1; next} rows && NF>=2 {print $1 "\t" $2 "\tglobal"}' ;;
        conda) conda list | awk '!/^#/ && NF>=3 && $3!="pypi_0" {print $1 "\t" $2 "\tconda-env"}' ;;
        pip|pip3)
            local -a flags
            if [[ -n ${VIRTUAL_ENV:-} ]]; then flags=(--local); kind=venv
            else flags=(--user); kind=user; fi
            "$source" --disable-pip-version-check list --format=columns "${flags[@]}" |
                awk -v k="$kind" 'NR>2 && NF>=2 {print $1 "\t" $2 "\t" k}' ;;
        *) return 1 ;;
    esac
)

remove_installed() {
    local source=$1 id=$2 version=$3 scope=$4
    case "$source" in
        appimage)
            contains "$appimage_dir/$id" "${appimages[@]}" && is_appimage "$appimage_dir/$id" || return 1
            run rm -- "$appimage_dir/$id" ;;
        apt) as_root "$apt_cmd" remove -- "$id" ;;
        pacman) as_root pacman -R -- "$id" ;;
        paru|yay) as_user "$source" -R -- "$id" ;;
        dnf|yum) as_root "$source" remove "${id%.*}-$version.${id##*.}" ;;
        zypper) zypper_transaction remove "$id=$version" ;;
        apk) as_root apk del "$id" ;;
        emerge) as_root emerge --ask --depclean "=$id" ;;
        flatpak)
            case "$scope" in
                user|system) as_user flatpak uninstall "--$scope" "$id" ;;
                *) as_user flatpak uninstall "--installation=$scope" "$id" ;;
            esac ;;
        snap) as_root snap remove "$id" ;;
        brew) as_user brew uninstall "--$scope" "$id" ;;
        port) as_root port uninstall "$id" "@$version" ;;
        mas) as_root mas uninstall "$id" ;;
        nix)
            if [[ -e ${NIX_PROFILE:-$HOME/.nix-profile}/manifest.nix ]]; then run nix-env -e "$id"
            elif [[ $scope == /nix/store/* ]]; then run nix --extra-experimental-features 'nix-command flakes' profile remove "$scope"
            else run nix --extra-experimental-features 'nix-command flakes' profile remove "$id"; fi ;;
        npm) run npm uninstall --global -- "$id" ;;
        cargo) run cargo uninstall "$id" ;;
        gem) run gem uninstall "$id" ;;
        composer) run composer global remove "$id" ;;
        dotnet) run dotnet tool uninstall --global "$id" ;;
        conda) run conda remove "$id" ;;
        pip|pip3) run "$source" uninstall "$id" ;;
        *) error "Unsupported removal source: $source"; return 1 ;;
    esac
}

manage_installed() {
    local source inventory='' output matches term row id version scope title owner label picked_index
    local incomplete=0 rank requested=$manager
    local -a owners labels rows planned
    owners=(); planned=()
    # AUR packages share the local Pacman database. Query foreign packages for the AUR alias.
    if [[ $os == Linux ]]; then
        case "$requested" in aur|pacman|paru|yay)
            case "$requested" in aur|pacman) requested=pacman ;; esac
            if [[ $requested == pacman ]] && ! has pacman; then
                if available paru; then requested=paru; elif available yay; then requested=yay; fi
            fi ;;
        esac
    fi
    if [[ -n $requested ]]; then
        contains "$manager" "${installers[@]}" "${registries[@]}" ||
            { error "Unsupported installed-package manager: $manager"; return 2; }
        install_manager_available "$requested" || { error "$requested is unavailable."; return 1; }
        owners=("$requested")
    else
        for source in "${installers[@]}" "${registries[@]}"; do
            case "$source" in
                aur) continue ;; # shared local database
                pacman) if ! has pacman; then
                    if available paru; then source=paru; elif available yay; then source=yay; fi
                fi ;;
                yum|zypper) if contains dnf "${owners[@]}" || contains yum "${owners[@]}"; then continue; fi ;;
            esac
            install_manager_available "$source" && owners+=("$source")
        done
    fi
    (( ${#owners[@]} )) || { error "No usable package manager on $os."; return 1; }
    for source in "${owners[@]}"; do
        if ! output=$(installed_records "$source" | awk -F '\t' -v m="$source" '
            m=="appimage" || $1 ~ /^([[:alnum:]]|@[[:alnum:]_.-]+\/)[[:alnum:]@+._:\/-]*$/ {
                title=$4; gsub(/[[:cntrl:]]/,"",title)
                print m "\t" $1 "\t" ($2!="" ? $2 : "-") "\t" ($3!="" ? $3 : "-") "\t" (title!="" ? title : "-")
            }'); then
            error "Could not read installed packages from $source."; incomplete=1; continue
        fi
        [[ -z $output ]] || inventory+="$output"$'\n'
    done
    for term in "${@:-}"; do
        matches=$(printf '%s' "$inventory" | LC_ALL=C awk -F '\t' -v q="$term" '
            BEGIN {q=tolower(q)}
            {id=tolower($2); title=tolower($5); if ($5=="-") title=""
             if (q=="" || id==q || title==q) rank=0
             else if (index(id,q)==1 || index(title,q)==1) rank=1
             else if (index(id,q) || index(title,q)) rank=2
             else next
             print rank "\t" $0}
        ' | LC_ALL=C sort -u) || return 1
        if [[ -z $matches ]]; then
            if [[ -n $term ]]; then error "No installed package matched '$term'."
            else printf 'No installed packages found.\n'; fi
            [[ $action == list ]] && return "$incomplete"
            return 1
        fi
        labels=(); rows=()
        while IFS=$'\t' read -r rank owner id version scope title; do
            label="$id [$owner]"
            [[ $version == - ]] || label+="  $version"
            [[ $scope == - ]] || label+="  ($scope)"
            [[ $title == - ]] || label+="  $title"
            if [[ $action == info ]]; then printf '%s  Installed at %s/%s\n' "$label" "$appimage_dir" "$id"; continue; fi
            if [[ $action == list || $action == search ]]; then printf '%s\n' "$label"; continue; fi
            labels+=("$label"); rows+=("$owner"$'\t'"$id"$'\t'"$version"$'\t'"$scope")
        done <<< "$matches"
        [[ $action == remove ]] || return "$incomplete"
        IFS=$'\t' read -r owner id version scope <<< "${rows[0]}"
        if (( ${#rows[@]} == 1 && !incomplete )) && [[ $id == "$term" ]]; then picked_index=0
        else pick_row "$term" || { error 'Removal cancelled.'; return 1; }; fi
        row=${rows[picked_index]}
        contains "$row" "${planned[@]}" || planned+=("$row")
    done
    for row in "${planned[@]}"; do
        IFS=$'\t' read -r owner id version scope <<< "$row"
        printf 'Removing %s [%s]\n' "$id" "$owner"
        remove_installed "$owner" "$id" "$version" "$scope" || return 1
    done
}

# Each step owns one tool or one kind of user data.
update_images() {
    local runtime=$1 listing image digest failed=0
    if (( dry_run )); then
        run "$runtime" image ls --digests --format '{{.Repository}}:{{.Tag}} {{.Digest}}'
        printf '  Pull each tagged image that has a registry digest.\n'
        return 0
    fi
    listing=$("$runtime" image ls --digests --format '{{.Repository}}:{{.Tag}} {{.Digest}}' | sort -u) || return 1
    while read -r image digest; do
        [[ $digest == sha256:* && $image != *'<none>'* && $image != -* && -n $image ]] || continue
        run "$runtime" pull "$image" || failed=1
    done <<< "$listing"
    return "$failed"
}

deploy_compose_services() {
    run "${command[@]}" pull --ignore-buildable -- "${services[@]}" &&
        run "${command[@]}" up -d --no-deps --no-build --pull never "${scales[@]}" -- "${services[@]}"
}

update_compose() {
    local file service listing
    local -a command services scales
    command=(docker compose)
    services=()
    scales=()
    for file in "${compose_files[@]}"; do command+=(-f "$file"); done
    if (( dry_run )); then
        run "${command[@]}" ps --status running --services
        printf '  Pull running services, then run up -d --no-deps --no-build for those services.\n'
        return 0
    fi
    listing=$("${command[@]}" ps --status running --services | sort -u) || return 1
    while IFS= read -r service; do
        [[ -n $service ]] || continue
        services+=("$service")
    done <<< "$listing"
    if (( ${#services[@]} == 0 )); then
        printf 'No running services in the selected Compose project.\n'
        return 0
    fi
    deploy_compose_services
}

update_running_project() (
    local project=$1 directory=$2 configs=$3 environment=$4 file service count
    local -a command services scales files
    command=(docker compose --project-name "$project" --project-directory "$directory")
    services=()
    scales=()
    [[ $directory == /* && -n $configs ]] && cd -- "$directory" || {
        error "Cannot locate Compose project $project. Check its working directory and file labels."
        return 1
    }
    IFS=, read -r -a files <<< "$configs"
    for file in "${files[@]}"; do
        [[ -f $file && -r $file ]] || { error "Cannot read $project Compose file: $file"; return 1; }
        command+=(-f "$file")
    done
    if [[ -n $environment ]]; then
        IFS=, read -r -a files <<< "$environment"
        for file in "${files[@]}"; do
            [[ -f $file && -r $file ]] || { error "Cannot read $project environment file: $file"; return 1; }
            command+=(--env-file "$file")
        done
    fi
    while read -r service count; do
        [[ $service =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && $count =~ ^[1-9][0-9]*$ ]] || return 1
        services+=("$service")
        scales+=(--scale "$service=$count")
    done
    printf 'Updating Compose project %s (%s)\n' "$project" "${services[*]}"
    deploy_compose_services
)

update_running_compose() {
    local format listing projects project directory configs environment replicas failed=0
    format='{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.project.config_files"}}|{{.Label "com.docker.compose.project.environment_file"}}|{{.Label "com.docker.compose.oneoff"}}|{{.Label "com.docker.compose.service"}}'
    if (( dry_run )); then
        printf '  Discover running Compose projects, pull their images and run docker compose up -d for running services.\n'
        return 0
    fi
    listing=$(docker ps --filter status=running --filter label=com.docker.compose.project --format "$format") || return 1
    [[ -n $listing ]] || return 0
    projects=$(awk -F '|' 'tolower($5)!="true" && $1!="" {print $1}' <<< "$listing" | sort -u) || return 1
    while IFS= read -r project; do
        [[ -n $project ]] || continue
        # Mixed labels can indicate a partial deployment. Never guess which files to use.
        replicas=$(awk -F '|' -v project="$project" '
            $1==project && tolower($5)!="true" {
                if (NF!=6 || $6=="") exit 1
                key=$2 FS $3 FS $4
                if (seen && key!=first) exit 1
                first=key; seen=1; count[$6]++
            }
            END {for (service in count) print service, count[service]}
        ' <<< "$listing" | sort) || {
            error "Inconsistent Compose labels for $project. Skipping this project."
            failed=1
            continue
        }
        IFS='|' read -r directory configs environment < <(
            awk -F '|' -v project="$project" '$1==project && tolower($5)!="true" {print $2 FS $3 FS $4; exit}' <<< "$listing"
        )
        update_running_project "$project" "$directory" "$configs" "$environment" <<< "$replicas" || failed=1
    done <<< "$projects"
    return "$failed"
}

update_docker() {
    if (( ${#compose_files[@]} )); then
        update_compose
        return $?
    fi
    local failed=0
    update_images docker || failed=1
    update_running_compose || failed=1
    return "$failed"
}

update_repos() {
    local path failed=0
    for path in "$@"; do
        run git -C "$path" pull --ff-only || failed=1
    done
    return "$failed"
}

update_shell_plugins() {
    local path base=${ZSH:-$HOME/.oh-my-zsh} failed=0
    local custom=${ZSH_CUSTOM:-$base/custom}
    for path in "$base" "$custom"/plugins/* "$custom"/themes/*; do
        [[ -e $path/.git ]] || continue
        update_repos "$path" || failed=1
    done
    return "$failed"
}

update_conda() {
    local name failed=0
    if (( ${#conda_envs[@]} == 0 )); then
        run conda update --all; return $?
    fi
    for name in "${conda_envs[@]}"; do
        run conda update --name "$name" --all || failed=1
    done
    return "$failed"
}

update_npm() {
    if (( npm_sudo )); then as_root -H npm update --global; return; fi
    local prefix modules path
    prefix=$(npm prefix --global) || return 1
    [[ $prefix == /* && $prefix != *$'\n'* ]] || { error 'npm returned an invalid global prefix.'; return 1; }
    modules=${prefix%/}/lib/node_modules
    # npm writes global packages, scoped packages and executable links in these directories.
    for path in "$modules" "${prefix%/}/bin" "$modules"/*/ "$modules"/@*/*/; do
        if [[ $path == */ ]] && [[ ! -d $path || -L ${path%/} ]]; then continue; fi
        path=${path%/}
        while [[ ! -e $path && -n $path ]]; do path=${path%/*}; done
        path=${path:-/}
        if [[ ! -w $path || ! -x $path ]]; then
            printf 'npm needs administrator access for %s\n' "$path"
            as_root -H npm update --global --prefix "$prefix"
            return $?
        fi
    done
    run npm update --global
}

update_remotes() {
    local host failed=0
    for host in "${remotes[@]}"; do
        if [[ -t 0 ]]; then run ssh -t -- "$host" universal-updater update
        else run ssh -o BatchMode=yes -- "$host" universal-updater update
        fi || failed=1
    done
    return "$failed"
}

fwupd() {
    local status=0
    as_root fwupdmgr "$1" || status=$?
    # fwupd returns 2 when the command succeeded and had nothing to do.
    if (( status == 2 )); then return 0; fi
    return "$status"
}

update_manager() {
    case "$1" in
        appimage) update_appimages ;;
        apt) as_root "$apt_cmd" update && as_root "$apt_cmd" upgrade -y ;;
        snap) as_root snap refresh ;;
        flatpak) as_user flatpak update -y ;;
        pacman) as_root pacman -Syu --noconfirm ;;
        paru|yay) as_user "$1" -Syu --noconfirm ;;
        dnf) as_root dnf upgrade -y ;;
        yum) as_root yum update -y ;;
        zypper) as_root zypper refresh && zypper_transaction --non-interactive update ;;
        emerge) as_root emerge --sync && as_root emerge -uDN --ask=n @world ;;
        apk) as_root apk update && as_root apk upgrade ;;
        fwupdmgr)
            fwupd refresh || return 1
            if (( check_firmware )); then fwupd get-updates; else fwupd update; fi ;;
        brew) as_user brew update && as_user brew upgrade ;;
        softwareupdate) as_root softwareupdate --install --all ;;
        port) as_root port selfupdate && as_root port upgrade outdated ;;
        mas) run mas upgrade ;;
        nix)
            if [[ -e ${NIX_PROFILE:-$HOME/.nix-profile}/manifest.nix ]]; then run nix-env -u
            else run nix --extra-experimental-features 'nix-command flakes' profile upgrade --all; fi ;;
        rustup) run rustup update ;;
        cargo) run cargo install-update -a ;;
        pipx) run pipx upgrade-all ;;
        uv) run uv tool upgrade --all ;;
        conda) update_conda ;;
        npm) update_npm ;;
        pnpm) run pnpm update --global ;;
        yarn)
            if (( dry_run )); then printf '  Yarn Classic: yarn global upgrade\n'; return 0; fi
            local version; version=$(yarn --version) || return 1
            if [[ $version == 1.* ]]; then run yarn global upgrade
            else printf 'Skipping global packages (Yarn Classic only).\n'; fi ;;
        bun) run bun update --global ;;
        gem) run gem update ;;
        dotnet) run dotnet tool update --global --all ;;
        composer) run composer global update ;;
        mise) run mise upgrade ;;
        gh) run gh extension upgrade --all ;;
        code|code-insiders|codium) run "$1" --update-extensions ;;
        nvim) run nvim --headless '+execute exists(":Lazy")==2 ? "Lazy! update" : exists(":PlugUpdate")==2 ? "PlugUpdate!" : "echo 0"' '+qa!' ;;
        vim)
            local vimrc features
            for vimrc in "$HOME/.vimrc" "$HOME/.vim/vimrc" "${XDG_CONFIG_HOME:-$HOME/.config}/vim/vimrc"; do
                if [[ -r $vimrc ]]; then
                    if (( !dry_run )); then
                        features=$(vim --version) || return 1
                        if [[ $features =~ (^|[[:space:]])-eval([[:space:]]|$) ]]; then
                            printf 'Skipping vim-plug (this Vim build lacks +eval).\n'; return 0
                        fi
                    fi
                    run vim -Nu "$vimrc" -es '+execute exists(":PlugUpdate")==2 ? "PlugUpdate!" : "echo 0"' '+qa!'
                    return $?
                fi
            done
            printf 'Skipping vim-plug (no user Vim configuration found).\n' ;;
        emacs) run emacs --batch --load package --funcall package-initialize --funcall package-refresh-contents --funcall package-upgrade-all ;;
        oh-my-zsh) update_shell_plugins ;;
        tpm) run "${TMUX_PLUGIN_MANAGER_PATH:-$HOME/.tmux/plugins}/tpm/bin/update_plugins" all ;;
        gext) run gext update ;;
        docker) update_docker ;;
        podman) update_images podman ;;
        git) update_repos "${repos[@]}" ;;
        freshclam) as_root freshclam ;;
        tldr) run tldr --update ;;
        remote) update_remotes ;;
    esac
}

clean_cache() {
    local cache=$1 version
    case "$cache" in
        paru|yay|pacman) cache=pacman; has paccache || return 0 ;;
    esac
    contains "$cache" "${cleanup_order[@]}" || return 0
    contains "$cache" "${cleaned[@]}" && return 0
    cleaned+=("$cache")
    printf 'Cleaning %s cache\n' "$cache"
    case "$cache" in
        apt) as_root "$apt_cmd" autoclean ;;
        dnf|yum) as_root "$1" clean packages ;;
        zypper) as_root zypper clean ;;
        brew) as_user brew cleanup ;;
        uv) run uv cache prune ;;
        pnpm) run pnpm store prune ;;
        pacman) as_root paccache -r -k 3 ;;
        npm) run npm cache verify ;;
        conda) run conda clean --tarballs --index-cache --yes ;;
        composer) run composer --no-plugins --no-scripts clear-cache --gc ;;
        dotnet) run dotnet nuget locals http-cache --clear ;;
        mise) run mise cache prune ;;
        docker) run docker builder prune --filter until=168h --force ;;
        go) GOTOOLCHAIN=local run go clean -cache -testcache ;;
        ccache) run ccache --cleanup ;;
        pip) if has pip3; then run pip3 cache purge; else run pip cache purge; fi ;;
        yarn)
            if (( dry_run )); then printf '  Yarn Classic: yarn cache clean\n'; return 0; fi
            version=$(yarn --version) || return 1
            if [[ $version == 1.* ]]; then run yarn cache clean
            else printf 'Skipping cache cleanup (Yarn Classic only).\n'; fi ;;
    esac
}

offer_snapshot() {
    local answer
    has timeshift || return 0
    if (( dry_run )); then
        printf 'Optional Timeshift snapshot (interactive runs):\n'
        as_root timeshift --create --comments 'Pre-upgrade snapshot' --tags D
    elif [[ -t 0 ]]; then
        read -r -p 'Create a Timeshift snapshot before updating? [Y/n] ' answer || return 0
        case "$answer" in
            ''|[Yy]*) as_root timeshift --create --comments 'Pre-upgrade snapshot' --tags D ||
                        error 'Timeshift snapshot failed. Continuing with updates.' ;;
        esac
    fi
}

contains() {
    local value=$1 item
    shift
    for item in "$@"; do [[ $item != "$value" ]] || return 0; done
    return 1
}

add_setting() {
    local key=$1 value=$2
    [[ -n $value && $value != -* ]] || { error "Missing value for $key."; return 2; }
    case "$key" in
        only) only+=("$value") ;;
        disable) disabled+=("$value") ;;
        compose-file)
            [[ -f $value && -r $value ]] || { error "Cannot read Compose file: $value"; return 2; }
            compose_files+=("$value") ;;
        repo) repos+=("$value") ;;
        conda-env) conda_envs+=("$value") ;;
        remote)
            [[ $value =~ ^([[:alnum:]_.-]+@)?[[:alnum:]][[:alnum:]._-]*$ ]] ||
                { error "Invalid SSH host: $value"; return 2; }
            remotes+=("$value") ;;
        pre-hook|post-hook)
            [[ $value == /* && -f $value && -x $value ]] ||
                { error "A hook must be an absolute executable file: $value"; return 2; }
            if [[ $key == pre-hook ]]; then pre_hooks+=("$value"); else post_hooks+=("$value"); fi ;;
        *) error "Unknown setting: $key"; return 2 ;;
    esac
}

read_config() {
    local line
    [[ -f $1 && -r $1 ]] || { error "Cannot read config: $1"; return 2; }
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        case "$line" in ''|'#'*) continue ;; *=*) add_setting "${line%%=*}" "${line#*=}" || return 2 ;;
            *) error "Expected key=value in $1"; return 2 ;;
        esac
    done < "$1"
}

main() {
    local action=update manager='' dry_run=0 show_skipped=0 retry=0 cleanup=0 check_firmware=0 npm_sudo=0
    local os candidate package apt_cmd=apt-get aur_helper=''
    local hook scope=0 arch_selected=0 reply
    local -a cleanup_order cleaned
    cleaned=()
    local appimage_dir="$HOME/AppImages" file local_images=0
    local -a appimages
    appimages=()
    local -a compose_files installers sources registries registry_sources update_order selected packages failed only disabled repos conda_envs remotes pre_hooks post_hooks
    installers=(); sources=(); registry_sources=(); update_order=(); selected=(); packages=(); failed=()
    compose_files=(); only=(); disabled=(); repos=(); conda_envs=(); remotes=(); pre_hooks=(); post_hooks=()
    case "${1:-}" in
        help) usage; return 0 ;;
        update|cleanup|install|info|search|list|remove|steps) action=$1; shift ;;
        ''|--*|-h) ;;
        *) error "Unknown command: $1"; return 2 ;;
    esac
    while (( $# )); do
        case "$1" in
            -h|--help) usage; return 0 ;;
            --config|--pre-hook|--post-hook|--remote|--compose-file|--repo|--conda-env|--retry|--cleanup|--check-firmware)
                [[ $action != cleanup ]] || { error "$1 requires the update command."; return 2; } ;;
        esac
        case "$1" in
            --dry-run) dry_run=1 ;;
            --show-skipped) show_skipped=1 ;;
            --retry) retry=1 ;;
            --cleanup) cleanup=1; scope=1 ;;
            --npm-sudo)
                [[ $action == update ]] || { error '--npm-sudo requires the update command.'; return 2; }
                npm_sudo=1 ;;
            --check-firmware) check_firmware=1; scope=1 ;;
            --manager)
                [[ -z $manager && -n ${2:-} && $2 != -* ]] || { error 'Supply one manager.'; return 2; }
                manager=$2; shift ;;
            --only|--disable|--compose-file|--repo|--conda-env|--remote|--pre-hook|--post-hook)
                add_setting "${1#--}" "${2:-}" || return 2
                scope=1; shift ;;
            --config) read_config "${2:-}" || return 2; scope=1; shift ;;
            -*) error "Unknown option: $1"; return 2 ;;
            *) packages+=("$1") ;;
        esac
        shift
    done
    if [[ $action == info || $action == install || $action == search || $action == list || $action == remove ]]; then
        [[ $action == list ]] || (( ${#packages[@]} )) || { error "$action requires a package name."; return 2; }
        if [[ $action == list ]] && (( ${#packages[@]} > 1 )); then error 'list takes one optional filter.'; return 2; fi
        (( !scope && !show_skipped && !retry )) || { error 'Update options require the update command.'; return 2; }
        if [[ $action == info || $action == search || $action == list ]] && (( dry_run )); then error "$action is read-only."; return 2; fi
        for package in "${packages[@]}"; do
            if [[ $action == install && $package == *.[Aa][Pp][Pp][Ii][Mm][Aa][Gg][Ee] && ( -z $manager || $manager == appimage ) ]]; then
                local_images=1
                continue
            fi
            if ! package_id "$package" && ! [[ $package =~ ^[[:alnum:]][[:alnum:]\ ._+-]*[[:alnum:]]$ ]]; then
                error "Invalid package name: $package"; return 2
            fi
        done
    elif (( ${#packages[@]} )); then
        error "$action takes no package names."; return 2
    fi

    os=$(uname -s) || return 1
    if (( local_images )) || [[ $action == install && $manager == appimage ]]; then
        [[ $os == Linux && $EUID != 0 && $HOME == /* ]] || { error 'Install AppImages as a Linux login user.'; return 1; }
        install_appimages "${packages[@]}"; return $?
    fi
    case "$os" in
        Linux)
            if [[ $EUID != 0 && $HOME == /* && $action != cleanup && $action != install ]]; then
                for file in "$appimage_dir"/[[:alnum:]]*.[Aa][Pp][Pp][Ii][Mm][Aa][Gg][Ee]; do
                    if is_appimage "$file"; then appimages+=("$file"); fi
                done
            fi
            has apt-get || apt_cmd=apt
            installers=(apt dnf yum zypper pacman apk emerge aur flatpak snap brew nix)
            cleanup_order=(pacman apt dnf yum zypper)
            update_order=(paru yay pacman apt snap flatpak dnf yum zypper emerge apk fwupdmgr gext appimage) ;;
        Darwin)
            installers=(brew port mas nix)
            cleanup_order=()
            update_order=(brew port mas softwareupdate) ;;
        *) error "The Bash entry point supports Linux and macOS."; return 1 ;;
    esac
    update_order+=(nix rustup cargo pipx uv conda npm pnpm yarn bun gem dotnet composer
        mise gh code code-insiders codium nvim vim emacs oh-my-zsh tpm
        docker podman git freshclam tldr remote)
    cleanup_order+=(brew uv conda npm pnpm yarn pip composer dotnet mise docker go ccache)
    if [[ $action == cleanup ]]; then update_order=("${cleanup_order[@]}"); fi

    if [[ $action == info || $action == install || $action == search || $action == list || $action == remove ]]; then
        registries=(npm cargo gem conda composer dotnet)
        if [[ $manager == pip ]] || ! has pip3; then registries+=(pip); else registries+=(pip3); fi
        if [[ $os == Linux ]]; then
            for candidate in paru yay; do
                if available "$candidate"; then aur_helper=$candidate; break; fi
            done
            if [[ $action == list || $action == remove || $manager == appimage ]]; then
                installers+=(appimage)
            fi
            # An explicitly selected helper keeps its native repo + AUR behavior.
            case "$manager" in paru|yay) installers+=("$manager") ;; esac
        fi
        if [[ $action == list || $action == remove || $manager == appimage ]]; then
            if [[ $action == info || $action == search ]]; then
                for package in "${packages[@]}"; do manage_installed "$package" || return 1; done
                return 0
            fi
            manage_installed "${packages[@]}"; return $?
        fi
        if [[ -n $manager ]]; then
            contains "$manager" "${installers[@]}" "${registries[@]}" || { error "Unsupported installer: $manager"; return 2; }
            if [[ $manager == aur && -z $aur_helper ]]; then
                error 'AUR search and installation require paru or yay on PATH for your login user.'; return 1
            fi
            install_manager_available "$manager" || { error "$manager is unavailable."; return 1; }
            sources=("$manager")
        else
            if [[ $os == Linux && -z $aur_helper ]] && has pacman && (( !dry_run )); then
                error 'Skipping AUR: paru or yay must be available on PATH for your login user.'
            fi
            for candidate in "${installers[@]}"; do
                install_manager_available "$candidate" && sources+=("$candidate")
            done
            for candidate in "${registries[@]}"; do
                install_manager_available "$candidate" && registry_sources+=("$candidate")
            done
            (( ${#sources[@]} )) || { error "No usable package manager on $os."; return 1; }
        fi
        if [[ $action == info ]]; then
            local chosen_id chosen_manager
            for package in "${packages[@]}"; do
                choose_package "$package" 0 "${sources[@]}" || return 1
                show_info "$chosen_manager" "$chosen_id" || return 1
            done
            return 0
        fi
        resolve_install "${packages[@]}"; return $?
    fi

    if [[ -n $manager ]]; then only+=("$manager"); fi
    for candidate in "${only[@]}" "${disabled[@]}"; do
        contains "$candidate" "${update_order[@]}" || { error "Unknown $action step for $os: $candidate"; return 2; }
    done
    for candidate in "${update_order[@]}"; do
        if [[ $action == steps ]]; then
            if available "$candidate"; then printf '%-16s available\n' "$candidate"
            else printf '%-16s unavailable\n' "$candidate"; fi || return 1
            continue
        fi
        if (( ${#only[@]} )) && ! contains "$candidate" "${only[@]}"; then continue; fi
        if contains "$candidate" "${disabled[@]}"; then
            (( show_skipped )) && printf 'Skipped %s (disabled)\n' "$candidate"
            continue
        fi
        if ! available "$candidate"; then
            if contains "$candidate" "${only[@]}"; then error "Requested step is unavailable: $candidate"; failed+=("$candidate")
            elif (( show_skipped )); then printf 'Skipped %s (unavailable)\n' "$candidate"; fi
            continue
        fi
        if (( ${#only[@]} == 0 )); then
            case "$candidate" in
                paru|yay|pacman) (( arch_selected )) && continue; arch_selected=1 ;;
                yum) contains dnf "${selected[@]}" && continue ;;
            esac
        fi
        selected+=("$candidate")
    done
    [[ $action == steps ]] && return 0
    (( ${#selected[@]} )) || { error "No usable $action step on $os."; return 1; }
    if [[ $action == cleanup ]]; then
        for candidate in "${selected[@]}"; do clean_cache "$candidate" || failed+=("$candidate"); done
        if (( ${#failed[@]} )); then error "Cleanup failed for: ${failed[*]}"; return 1; fi
        return 0
    fi
    for hook in "${pre_hooks[@]}"; do run "$hook" || return 1; done
    if [[ $os == Linux && ${#only[@]} == 0 ]]; then offer_snapshot; fi
    for candidate in "${selected[@]}"; do
        printf 'Updating with %s\n' "$candidate"
        while :; do
            if update_manager "$candidate"; then
                if (( cleanup )); then clean_cache "$candidate" || failed+=("$candidate (cleanup)"); fi
                break
            fi
            if (( retry )) && [[ -t 0 ]]; then
                read -r -p "Retry $candidate? [y/N] " reply && [[ $reply == [yY] ]] && continue
            fi
            failed+=("$candidate"); break
        done
    done
    for hook in "${post_hooks[@]}"; do run "$hook" || failed+=("$hook"); done
    if (( ${#failed[@]} )); then error "Update failed for: ${failed[*]}"; return 1; fi
    return 0
}

main "$@"
