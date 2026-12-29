#!/usr/bin/env bash

# Persistent per-project bwrap sandbox. Each sandbox gets its own $HOME at
# $SBX_ROOT/<name>/home and /tmp at $SBX_ROOT/<name>/tmp;
# $SBX_ROOT/<name>/config is sourced on the host and is never visible inside
# the sandbox.
#
# Note: this is not a jail. Agents make mistakes in their tool calls.
# The purpose of this script is to limit the damage mistakes can cause.
# Not to protect against malicious software. Use proper isolation for that.

set -euo pipefail

usage() {
    cat <<EOF
Usage: $0 [-dnN] [-p name] [-s session] [-a agent] [-o arg]... [path...] [-- cmd [args...]]
       $0 -L
  Paths are bound rw; the first must be a directory (used as working
  directory). They can be left out with -p if the sandbox config sets
  SBX_PATHS=(...).
  -- cmd: run cmd (e.g. fish) instead of the agent
  -a agent: 'claude' (default), 'codex', 'opencode', 'omp' or 'gemini';
            default can be set with SBX_AGENT=... in config
  -d: debug: print the sandbox layout and run bash (or the -- cmd)
  -n: dry run: print the sandbox layout and exit; sbx itself changes
      nothing, but the config is still sourced (it's bash, so any commands
      in it do run)
  -N: no network (--unshare-net), same as SBX_NET=0 in config
  -p name: sandbox name (default: the -s session name if no paths are given,
           else <basename>-<sha256(realpath)[:8]> of first path)
  -L: list existing sandboxes and exit
  -s session: resume this agent session
  -o arg: extra argument appended to the agent command, may be repeated
Sandboxes live in \${SBX_ROOT:-\$HOME/.sandboxes}/<name>/{home,tmp,config}

config (bash, sourced on the host; never visible inside):
  SBX_PATHS=(/abs/path ...)        rw binds, first is the cwd (if no paths given)
  SBX_EXTRA_RO_BINDS=(/abs/path ...)  ro binds
  SBX_AGENT=claude                 default agent (-a overrides)
  SBX_CLAUDE_PROFILE=work          required for Claude launches; uses ~/.claude-work
                                  (set to 'default' to use ~/.claude)
  SBX_NET=0                        no network (like -N)
  SBX_X11=1 SBX_WAYLAND=1 SBX_PIPEWIRE=1 SBX_GPU=1 SBX_KVM=1 SBX_UDMABUF=1
  SBX_SSH_AGENT=1                  agent socket + ~/.ssh/id_ed25519.pub
  SBX_GH=1                         host gh login, passed as GH_TOKEN
  SBX_ENV=(NAME ...)               host env vars to pass in. Only an allowlist
                                   (TERM, LANG, LC_*, ...) passes by default, so
                                   e.g. ANTHROPIC_API_KEY or GITHUB_TOKEN must
                                   be listed here
EOF
    exit 1
}

# die "message" ["extra line"...]
function die() {
    echo "Error: $1"
    shift
    [[ $# -eq 0 ]] || printf '%s\n' "$@"
    exit 1
}

# in_list x [list...]: is x one of the list items?
function in_list() {
    local x=$1 y
    shift
    for y; do
        [[ "$x" == "$y" ]] && return 0
    done
    return 1
}

SBX_ROOT="${SBX_ROOT:-$HOME/.sandboxes}"
SESSION_NAME=""
AGENT=""
DEBUG=0
DRYRUN=0
AGENT_EXTRA=()
SBX_NAME=""
NO_NET=0
LIST=0
VALUE_IDX=0 # index of the last argument consumed as a separate option value

while getopts ":dnNLp:s:a:o:" opt; do
    case "$opt" in
    d) DEBUG=1 ;;
    n) DRYRUN=1 ;;
    N) NO_NET=1 ;;
    L) LIST=1 ;;
    p) SBX_NAME="$OPTARG" ;;
    s) SESSION_NAME="$OPTARG" ;;
    a) AGENT="$OPTARG" ;;
    o) AGENT_EXTRA+=("$OPTARG") ;;
    *) usage ;;
    esac
    # "-o x" (not "-ox"): the value was the argument just consumed
    if [[ "$opt" == [psao] && "${*:OPTIND-1:1}" == "$OPTARG" ]]; then
        VALUE_IDX=$((OPTIND - 1))
    fi
done
# getopts eats a "--" right after the options; keep it so a command without
# paths ("sbx.sh -p foo -- fish") isn't taken for paths. A "--" that was an
# option's value ("-o --") doesn't count.
END_OF_OPTS=0
if [[ $OPTIND -gt 1 && "${*:OPTIND-1:1}" == "--" && $VALUE_IDX -ne $((OPTIND - 1)) ]]; then
    END_OF_OPTS=1
fi
shift $((OPTIND - 1))
if [[ "$END_OF_OPTS" -eq 1 ]]; then
    set -- -- "$@"
fi

if [[ "$LIST" -eq 1 ]]; then
    shopt -s nullglob
    dir_size() {
        if [[ -d "$1" ]]; then
            du -sh "$1" 2>/dev/null | cut -f1
        else
            echo "-"
        fi
    }
    printf '%-40s %8s %8s\n' NAME HOME TMP
    for d in "$SBX_ROOT"/*/; do
        printf '%-40s %8s %8s\n' "$(basename "$d")" "$(dir_size "$d/home")" "$(dir_size "$d/tmp")"
    done
    exit 0
fi

REAL_HOME=$(realpath -- "$HOME")
# a bind of $HOME (or a parent) would cover the sandbox home with the host's
function contains_home() {
    [[ "$1" == / || "$REAL_HOME/" == "$1/"* ]]
}
# resolve and check paths into PATHS; the first one must be a directory
function resolve_paths() {
    local arg p
    PATHS=()
    for arg; do
        p=$(realpath -m -- "$arg")
        [[ -e "$p" ]] || die "'$p' does not exist"
        [[ -r "$p" ]] || die "'$p' is not readable"
        if contains_home "$p"; then
            die "refusing to bind '$p', it contains \$HOME"
        fi
        PATHS+=("$p")
    done
    [[ -d "${PATHS[0]}" ]] || die "first path '${PATHS[0]}' must be a directory"
}

# paths up to "--", the rest is the command
CLI_PATHS=()
USER_CMD=()
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--" ]]; then
        shift
        USER_CMD=("$@")
        break
    fi
    [[ "$1" != -* ]] || die "'$1': options must come before paths (use -- to run a command)"
    CLI_PATHS+=("$1")
    shift
done

PATHS=()
if [[ ${#CLI_PATHS[@]} -gt 0 ]]; then
    resolve_paths "${CLI_PATHS[@]}"
fi

if [[ -z "$SBX_NAME" && ${#PATHS[@]} -eq 0 && -n "$SESSION_NAME" ]]; then
    SBX_NAME="$SESSION_NAME" # "sbx.sh -s foo" = sandbox foo, resume session foo
fi
if [[ -z "$SBX_NAME" ]]; then
    [[ ${#PATHS[@]} -gt 0 ]] || usage
    hash=$(printf '%s' "${PATHS[0]}" | sha256sum | cut -c1-8)
    SBX_NAME="$(basename "${PATHS[0]}")-$hash"
fi
if [[ "$SBX_NAME" == */* || "$SBX_NAME" == "." || "$SBX_NAME" == ".." ]]; then
    die "invalid sandbox name '$SBX_NAME'"
fi

SBX="$SBX_ROOT/$SBX_NAME"
# a dir holding just a hand-written config counts as an existing sandbox
if [[ ${#PATHS[@]} -eq 0 && ! -d "$SBX" ]]; then
    die "sandbox '$SBX_NAME' doesn't exist; create it with either:" \
        "  $(basename "$0") -p $SBX_NAME <path>..." \
        "  mkdir $SBX and put SBX_PATHS=(<path>...) in $SBX/config"
fi

# per-project config (host side only, never bound into the sandbox)
# shellcheck disable=SC2034 # some are only read indirectly, via the OPTIN table
SBX_X11=0 SBX_GPU=0 SBX_KVM=0 SBX_UDMABUF=0 SBX_WAYLAND=0 SBX_PIPEWIRE=0
SBX_SSH_AGENT=0 SBX_GH=0 SBX_NET=1 SBX_AGENT=claude
unset SBX_CLAUDE_PROFILE
SBX_PATHS=() SBX_EXTRA_RO_BINDS=() SBX_ENV=()
if [[ -f "$SBX/config" ]]; then
    # a syntax error would otherwise leave the rest of this script half-parsed
    # (-O extglob: bash -n doesn't run a config's "shopt -s extglob")
    if ! bash -O extglob -n "$SBX/config"; then
        echo "Error: syntax error in $SBX/config" >&2
        exit 1
    fi
    # its exit status is that of its last line, which is often a false
    # "cond && SBX_X=1"; that must not abort the script (set -e)
    # shellcheck source=/dev/null
    source "$SBX/config" || true
fi
if [[ -n "${SBX_EXTRA_BINDS+x}" ]]; then
    die "SBX_EXTRA_BINDS was merged into SBX_PATHS; move its entries there in $SBX/config"
fi
# relative config paths would depend on the caller's cwd, so reject them
for p in "${SBX_PATHS[@]}" "${SBX_EXTRA_RO_BINDS[@]}"; do
    [[ "$p" == /* ]] || die "'$p' in $SBX/config must be an absolute path"
done
for p in "${SBX_EXTRA_RO_BINDS[@]}"; do
    [[ -e "$p" ]] || die "SBX_EXTRA_RO_BINDS entry '$p' does not exist"
    if contains_home "$(realpath -- "$p")"; then
        die "refusing to bind '$p', it contains \$HOME"
    fi
done
# paths (all bound rw, first is the working dir): command line, else SBX_PATHS from config
if [[ ${#PATHS[@]} -eq 0 ]]; then
    [[ ${#SBX_PATHS[@]} -gt 0 ]] || die "no paths given and no SBX_PATHS in $SBX/config" \
        "  add e.g.: SBX_PATHS=(\"\$HOME/Projects/$SBX_NAME\")"
    resolve_paths "${SBX_PATHS[@]}"
fi
[[ "$NO_NET" -eq 1 ]] && SBX_NET=0

if [[ ${#USER_CMD[@]} -gt 0 && (-n "$AGENT" || ${#AGENT_EXTRA[@]} -gt 0) ]]; then
    die "-a and -o only apply to the agent, not to '-- ${USER_CMD[0]}'"
fi
if [[ "$DEBUG" -eq 1 && ${#USER_CMD[@]} -eq 0 ]]; then
    AGENT_CMD=(bash)
elif [[ ${#USER_CMD[@]} -gt 0 ]]; then
    AGENT_CMD=("${USER_CMD[@]}")
else
    AGENT="${AGENT:-$SBX_AGENT}" # -a beats SBX_AGENT from config
    case "$AGENT" in
    codex)
        AGENT_CMD=(codex --no-daemon -a never -s danger-full-access --no-alt-screen)
        [[ -n "$SESSION_NAME" ]] && AGENT_CMD+=(resume "$SESSION_NAME")
        ;;
    gemini)
        AGENT_CMD=(gemini -y)
        [[ -n "$SESSION_NAME" ]] && AGENT_CMD+=(-r "$SESSION_NAME")
        ;;
    opencode)
        AGENT_CMD=(opencode)
        [[ -n "$SESSION_NAME" ]] && AGENT_CMD+=(-s "$SESSION_NAME")
        ;;
    omp)
        AGENT_CMD=(omp)
        [[ -n "$SESSION_NAME" ]] && AGENT_CMD+=(--resume="$SESSION_NAME")
        ;;
    claude)
        AGENT_CMD=(claude --dangerously-skip-permissions)
        [[ -n "$SESSION_NAME" ]] && AGENT_CMD+=(--resume "$SESSION_NAME")
        ;;
    *)
        die "unknown agent '$AGENT' (supported: claude, codex, opencode, omp, gemini)"
        ;;
    esac
    AGENT_CMD+=("${AGENT_EXTRA[@]}")
fi

if [[ "${AGENT_CMD[0]##*/}" == claude && -z "${SBX_CLAUDE_PROFILE:-}" ]]; then
    die "Claude requires SBX_CLAUDE_PROFILE in $SBX/config" \
        "  Set SBX_CLAUDE_PROFILE=work, SBX_CLAUDE_PROFILE=private, or SBX_CLAUDE_PROFILE=default to use ~/.claude."
fi
SBX_CLAUDE_PROFILE="${SBX_CLAUDE_PROFILE-default}"
[[ "$SBX_CLAUDE_PROFILE" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] ||
    die "invalid SBX_CLAUDE_PROFILE in $SBX/config: '$SBX_CLAUDE_PROFILE' (use letters, digits, underscores or hyphens, starting with a letter or digit)"
CLAUDE_DIR="$HOME/.claude"
if [[ "$SBX_CLAUDE_PROFILE" != default ]]; then
    CLAUDE_DIR+="-$SBX_CLAUDE_PROFILE"
fi

# Everything that writes to disk; only runs once all checks passed, and never
# for a dry run.
function setup_sandbox() {
    if [[ ! -d "$SBX/home" ]]; then
        mkdir -p "$SBX/home"
        chmod 700 "$SBX" "$SBX/home"
        if [[ -f "$HOME/.gitconfig" ]]; then
            cp "$HOME/.gitconfig" "$SBX/home/.gitconfig"
        fi
        echo "Created sandbox '$SBX_NAME' at $SBX"
    fi
    # persistent per-sandbox /tmp (also created for sandboxes made before this existed)
    if [[ ! -d "$SBX/tmp" ]]; then
        mkdir -p "$SBX/tmp"
        chmod 1777 "$SBX/tmp"
    fi
    # per-sandbox rw known_hosts, seeded from the host (also fills the empty
    # mount-point file left behind by older versions that bound the host one)
    if [[ ! -s "$SBX/home/.ssh/known_hosts" && -f "$HOME/.ssh/known_hosts" ]]; then
        mkdir -p "$SBX/home/.ssh"
        chmod 700 "$SBX/home/.ssh"
        # the old mount-point file is empty and 0444, so remove instead of overwrite
        rm -f "$SBX/home/.ssh/known_hosts"
        cp "$HOME/.ssh/known_hosts" "$SBX/home/.ssh/known_hosts"
    fi
    # first fish start in this sandbox: seed it with a copy (not a bind) of the
    # host fish config; -L so symlinked files become real files
    if [[ ${#USER_CMD[@]} -gt 0 && "$(basename "${USER_CMD[0]}")" == "fish" ]] &&
        [[ ! -e "$SBX/home/.config/fish" && -d "$HOME/.config/fish" ]]; then
        mkdir -p "$SBX/home/.config"
        cp -RL "$HOME/.config/fish" "$SBX/home/.config/fish"
        echo "Copied ~/.config/fish into sandbox '$SBX_NAME'"
    fi
    if [[ "$SBX_CLAUDE_PROFILE" != default ]]; then
        (umask 077; mkdir -p -- "$CLAUDE_DIR")
        return
    fi
    # claude rewrites ~/.claude.json via write-temp-then-rename, which fails on
    # a bind-mounted file (EBUSY), so the file itself can't be bound. Move it
    # into ~/.claude (bound as a dir), symlink it, and point CLAUDE_CONFIG_DIR
    # there.
    if [[ -d "$HOME/.claude" && ! -L "$HOME/.claude.json" ]]; then
        if [[ -f "$HOME/.claude.json" ]]; then
            if [[ -e "$HOME/.claude/.claude.json" ]]; then
                # shellcheck disable=SC2088 # a literal ~ in the message
                die "~/.claude.json is a regular file but ~/.claude/.claude.json already exists; resolve manually"
            fi
            mv "$HOME/.claude.json" "$HOME/.claude/.claude.json"
            ln -s .claude/.claude.json "$HOME/.claude.json"
            echo "Migrated ~/.claude.json into ~/.claude/ and symlinked"
        elif [[ -e "$HOME/.claude/.claude.json" ]]; then
            ln -s .claude/.claude.json "$HOME/.claude.json"
            echo "Created ~/.claude.json symlink into ~/.claude/"
        fi
    fi
}
[[ "$DRYRUN" -eq 1 ]] || setup_sandbox

RUNTIME_DIR="/run/user/$(id -u)"
HOST_RUNTIME_DIR="${XDG_RUNTIME_DIR:-$RUNTIME_DIR}"

BWRAP_ARGS=(
    # must be first: everything below layers on top of the sandbox home
    --bind "$SBX/home" "$HOME"
    --bind "$SBX/tmp" /tmp # X11 socket binds below layer on top of this
    --proc /proc
    --dev /dev
    --tmpfs /run
    --perms 0700 --dir "$RUNTIME_DIR"
    --unshare-pid
    --unshare-ipc
    --unshare-uts
    --setenv XDG_RUNTIME_DIR "$RUNTIME_DIR"
    --setenv CLAUDE_CONFIG_DIR "$CLAUDE_DIR"
    --setenv GIT_SSH_COMMAND "ssh -F /dev/null"
    --setenv PATH "$HOME/.cargo/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
)

# --new-session guards against TIOCSTI injection into the host terminal, but it
# detaches the controlling tty and breaks interactive shells (fish). Kernels
# with legacy_tiocsti=0 already block TIOCSTI, so only add it where needed.
if [[ "$(cat /proc/sys/dev/tty/legacy_tiocsti 2>/dev/null || echo 1)" != "0" ]]; then
    BWRAP_ARGS+=(--new-session)
fi

# add "<kind> <path>" if path exists; kind is bind, ro-bind or dev-bind
function maybe() {
    if [[ -e "$2" ]]; then
        BWRAP_ARGS+=("--$1" "$2" "$2")
    fi
}

for p in /boot /usr /etc /opt /sys /var; do
    maybe ro-bind "$p"
done
BWRAP_ARGS+=(--symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64)

maybe ro-bind "/run/systemd/resolve"
maybe ro-bind "$HOME/.config/git/allowed_signers"
maybe ro-bind "$HOME/.risc0"
maybe bind "$HOME/.e16"

# Agent config/auth/sessions are shared with the host. For Claude, share only
# the selected profile so login and session resume follow that profile.
AGENT_DIRS=(
    "$HOME/.codex"
    "$HOME/.gemini"
    "$CLAUDE_DIR"
    "$HOME/.local/bin/claude"
    "$HOME/.local/share/claude"
    "$HOME/.local/state/claude"
    "$HOME/.omp"
    "$HOME/.config/omp"
    "$HOME/.config/opencode"
    "$HOME/.local/share/opencode"
    "$HOME/.local/state/opencode"
)
LINK_TARGETS=()
for d in "${AGENT_DIRS[@]}"; do
    if [[ "$d" == "$CLAUDE_DIR" && "$SBX_CLAUDE_PROFILE" != default ]]; then
        # Show the profile mount in dry runs even before the directory exists.
        BWRAP_ARGS+=(--bind "$d" "$d")
    else
        maybe bind "$d"
    fi
    # config symlinked from elsewhere (e.g. ~/.claude/settings.json -> a
    # dotfiles repo) would dangle inside, so bind the link targets. A linked
    # file needs its whole dir: agents save via write-temp-then-rename, which
    # fails on a bind-mounted file. That exposes the file's siblings too, so
    # refuse $HOME and its hidden top-level dirs (~/.ssh, ~/.gnupg, ~/.config).
    [[ -d "$d" ]] || continue
    d=$(realpath -- "$d") # e.g. ~/.claude -> a dotfiles repo
    while IFS= read -r -d '' link; do
        t=$(realpath -e -- "$link" 2>/dev/null) || continue
        [[ "$t" != "$d"/* ]] || continue
        [[ -d "$t" ]] || t=$(dirname -- "$t")
        if contains_home "$t" || [[ "$t" == "$REAL_HOME"/.* && "$t" != "$REAL_HOME"/.*/* ]]; then
            echo "Warning: not binding '$t' (target of $link): too broad" >&2
            continue
        fi
        in_list "$t" "${LINK_TARGETS[@]}" || LINK_TARGETS+=("$t")
    done < <(find "$d" -maxdepth 2 -type l -print0 2>/dev/null)
done

# opt-in binds: "<config var> <kind> <path>"
OPTIN=(
    "SBX_X11 bind $HOME/.Xauthority"
    "SBX_X11 bind /tmp/.X11-unix"
    "SBX_X11 bind /tmp/.XIM-unix"
    "SBX_X11 bind /tmp/.ICE-unix"
    "SBX_X11 bind /tmp/.font-unix"
    "SBX_GPU dev-bind /dev/dri"
    "SBX_KVM dev-bind /dev/kvm"
    "SBX_UDMABUF dev-bind /dev/udmabuf"
)
for entry in "${OPTIN[@]}"; do
    read -r var kind path <<<"$entry"
    if [[ "${!var}" == "1" ]]; then
        maybe "$kind" "$path"
    fi
done

# runtime-dir sockets are remapped from the host's XDG_RUNTIME_DIR
if [[ "$SBX_WAYLAND" == "1" && -n "${WAYLAND_DISPLAY:-}" ]]; then
    wl_sock="$WAYLAND_DISPLAY"
    [[ "$wl_sock" == /* ]] || wl_sock="$HOST_RUNTIME_DIR/$wl_sock"
    if [[ -e "$wl_sock" ]]; then
        BWRAP_ARGS+=(--bind "$wl_sock" "$RUNTIME_DIR/${wl_sock##*/}" --setenv WAYLAND_DISPLAY "${wl_sock##*/}")
    fi
fi
if [[ "$SBX_PIPEWIRE" == "1" ]]; then
    for s in pipewire-0 pipewire-0-manager; do
        if [[ -e "$HOST_RUNTIME_DIR/$s" ]]; then
            BWRAP_ARGS+=(--bind "$HOST_RUNTIME_DIR/$s" "$RUNTIME_DIR/$s")
        fi
    done
fi
# X11: the server may admit any process of this uid (xhost SI:localuser, e.g.
# under GDM) through its abstract socket, which the shared netns exposes even
# with SBX_X11=0; leaving DISPLAY out (env allowlist below) at least keeps apps
# from finding it by accident.
# The cookie file may live outside ~ (GDM: /run/user/<uid>/gdm/Xauthority).
if [[ "$SBX_X11" == "1" && -n "${XAUTHORITY:-}" && -f "$XAUTHORITY" ]]; then
    BWRAP_ARGS+=(--ro-bind "$XAUTHORITY" "$XAUTHORITY")
fi
SSH_BOUND=0
if [[ "$SBX_SSH_AGENT" == "1" && -S "${SSH_AUTH_SOCK:-}" ]]; then
    maybe ro-bind "$HOME/.ssh/id_ed25519.pub"
    BWRAP_ARGS+=(--ro-bind "$SSH_AUTH_SOCK" "$SSH_AUTH_SOCK")
    SSH_BOUND=1
elif [[ "$SBX_SSH_AGENT" == "1" && -n "${SSH_AUTH_SOCK:-}" ]]; then
    echo "Warning: SBX_SSH_AGENT=1 but no agent socket at '$SSH_AUTH_SOCK'; starting without it" >&2
elif [[ "$SBX_SSH_AGENT" == "1" ]]; then
    echo "Warning: SBX_SSH_AGENT=1 but SSH_AUTH_SOCK is unset; starting without it" >&2
fi
[[ "$SBX_NET" == "0" ]] && BWRAP_ARGS+=(--unshare-net)
# host gh login: hand over the token (works with keyring storage too); exported
# rather than --setenv so it doesn't show up in bwrap's argv
if [[ "$SBX_GH" == "1" && "$DRYRUN" -eq 1 ]]; then
    export GH_TOKEN="(dry run)" # only to show up in the layout's env list
elif [[ "$SBX_GH" == "1" ]]; then
    if gh_token=$(gh auth token 2>/dev/null) && [[ -n "$gh_token" ]]; then
        export GH_TOKEN="$gh_token"
    else
        echo "Warning: SBX_GH=1 but 'gh auth token' failed on the host; gh won't be logged in" >&2
    fi
fi

# project paths (rw), agent-config link targets (rw) and extra ro binds,
# parents before children (stable sort on the number of slashes) so the more
# specific bind wins: an ro subdir of a project stays ro, a project inside an
# ro parent stays rw
while IFS=$'\t' read -r _ kind p; do
    BWRAP_ARGS+=("--$kind" "$p" "$p")
done < <(
    {
        printf 'bind\t%s\n' "${PATHS[@]}" "${LINK_TARGETS[@]}"
        [[ ${#SBX_EXTRA_RO_BINDS[@]} -eq 0 ]] || printf 'ro-bind\t%s\n' "${SBX_EXTRA_RO_BINDS[@]}"
    } | awk -F'\t' '{ s = $2; print gsub("/", "/", s) "\t" $0 }' | sort -n -s -k1,1
)

# Herdr registers an absolute hook path under ~/.claude. The hook may have
# moved into the selected profile along with the rest of the Claude config.
if [[ "$SBX_CLAUDE_PROFILE" != default ]]; then
    herdr_hook="$HOME/.claude/hooks/herdr-agent-state.sh"
    if [[ -f "$herdr_hook" ]]; then
        BWRAP_ARGS+=(--ro-bind "$herdr_hook" "$herdr_hook")
    elif [[ -f "$CLAUDE_DIR/hooks/herdr-agent-state.sh" ]]; then
        BWRAP_ARGS+=(--ro-bind "$CLAUDE_DIR/hooks/herdr-agent-state.sh" "$herdr_hook")
    fi
fi

BWRAP_ARGS+=(--chdir "${PATHS[0]}" --die-with-parent -- "${AGENT_CMD[@]}")

# Pass only an allowlist of the host environment, so host tool settings
# (CARGO_HOME, VIRTUAL_ENV, ...) and stray secrets stay out. Un-exported here
# rather than --clearenv/--setenv so values never end up in bwrap's argv.
ENV_KEEP=(HOME PATH USER LOGNAME SHELL TERM COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION
    LANG LANGUAGE TZ EDITOR VISUAL PAGER NO_COLOR "${SBX_ENV[@]}")
# Herdr reads the agent hint from the host-visible bwrap process.
ENV_KEEP+=(HERDR_AGENT)
[[ "$SBX_X11" == "1" ]] && ENV_KEEP+=(DISPLAY XAUTHORITY)
[[ "$SSH_BOUND" == "1" ]] && ENV_KEEP+=(SSH_AUTH_SOCK)
[[ "$SBX_GH" == "1" ]] && ENV_KEEP+=(GH_TOKEN)
for v in $(compgen -e); do
    # shellcheck disable=SC2163 # un-export the variable named by $v
    [[ "$v" == LC_* ]] || in_list "$v" "${ENV_KEEP[@]}" || export -n "$v"
done
# exported functions (BASH_FUNC_*) aren't listed by compgen -e
while read -r _ _ f; do
    # shellcheck disable=SC2163 # un-export the function named by $f
    export -nf "$f"
done < <(declare -Fx)

# human-readable view of BWRAP_ARGS plus what the sandbox gets (-n/-d);
# env lists names only, never values
function bind_note() {
    local d=$1
    if [[ "$d" == "$HOME" ]]; then
        echo "sandbox home"
    elif [[ "$d" == /tmp ]]; then
        echo "sandbox tmp"
    elif [[ "$d" == "${PATHS[0]}" ]]; then
        echo "project, cwd"
    elif in_list "$d" "${PATHS[@]}"; then
        echo "project"
    elif in_list "$d" "${SBX_EXTRA_RO_BINDS[@]}"; then
        echo "extra ro"
    elif in_list "$d" "${AGENT_DIRS[@]}"; then
        echo "agent config, shared"
    elif in_list "$d" "${LINK_TARGETS[@]}"; then
        echo "agent config link target, shared"
    fi
}
function print_layout() {
    local i=0 a kind src dest note net=on ns=() envs=() cmd=() cwd=""
    if [[ -d "$SBX/home" ]]; then
        echo "sandbox $SBX"
    else
        echo "sandbox $SBX (would be created)"
    fi
    while ((i < ${#BWRAP_ARGS[@]})); do
        a=${BWRAP_ARGS[i]}
        case "$a" in
        --bind | --ro-bind | --dev-bind)
            src=${BWRAP_ARGS[i + 1]} dest=${BWRAP_ARGS[i + 2]}
            case "$a" in --bind) kind=rw ;; --ro-bind) kind=ro ;; *) kind=dev ;; esac
            [[ "$src" == "$dest" ]] && src="" || src=" <- $src"
            note=$(bind_note "$dest")
            printf '%-6s %s%s%s\n' "$kind" "$dest" "$src" "${note:+  ($note)}"
            i=$((i + 3))
            ;;
        --symlink)
            printf '%-6s %s -> %s\n' link "${BWRAP_ARGS[i + 2]}" "${BWRAP_ARGS[i + 1]}"
            i=$((i + 3))
            ;;
        --setenv)
            envs+=("${BWRAP_ARGS[i + 1]}")
            i=$((i + 3))
            ;;
        --proc | --dev | --tmpfs | --dir)
            printf '%-6s %s\n' "${a#--}" "${BWRAP_ARGS[i + 1]}"
            i=$((i + 2))
            ;;
        --chdir)
            cwd=${BWRAP_ARGS[i + 1]}
            i=$((i + 2))
            ;;
        --perms) i=$((i + 2)) ;;
        --unshare-* | --new-session)
            [[ "$a" == --unshare-net ]] && net=off
            ns+=("${a#--}")
            i=$((i + 1))
            ;;
        --)
            cmd=("${BWRAP_ARGS[@]:i+1}")
            break
            ;;
        *) i=$((i + 1)) ;;
        esac
    done
    read -ra envs <<<"$( (
        compgen -e
        printf '%s\n' "${envs[@]}"
    ) | sort -u | tr '\n' ' ')"
    printf '%-6s %s\n' ns "${ns[*]}" net "$net" cwd "$cwd" env "${envs[*]}"
    printf '%-6s' cmd
    printf ' %q' "${cmd[@]}"
    echo
}
if [[ "$DRYRUN" -eq 1 || "$DEBUG" -eq 1 ]]; then
    print_layout
fi
[[ "$DRYRUN" -eq 0 ]] || exit 0

exec bwrap "${BWRAP_ARGS[@]}"
