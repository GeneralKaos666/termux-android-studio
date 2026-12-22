#!/data/data/com.termux/files/usr/bin/bash
#
# Termux Studio — interactive installer for a fresh (or reinstalled) Termux.
#
# This repo ships ONLY the things you cannot just download: the self-built native aarch64
# aapt2 (parses SDK 35/36/37 resources.arsc) and the `studio` toolchain (CLI + TUI + project
# generator + compatibility adapter). Everything else — JDKs, Gradle, the Android SDK — is
# downloaded here on demand.
#
# Usage:   git clone <this-private-repo> ~/termux-studio && bash ~/termux-studio/install.sh
#
# Interactive mode lets you edit install paths, pick individual packages/SDK components,
# choose the aapt2 mode and deployed files, tune gradle.properties, toggle .bashrc env,
# and review a summary before anything is changed.
#
# Flags:
#   -y, --yes        non-interactive: accept all defaults without prompting
#   --build-aapt2    preselect build-aapt2 source scripts + AAPT2 build deps
#   --no-sdk         preselect skipping Android SDK download/setup
#   --help, -h       show this help

set -o pipefail
REPO="$(cd "$(dirname "$0")" && pwd)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
ok()   { echo -e "${GREEN}[✓]${NC} $*"; }
info() { echo -e "${CYAN}[i]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*" >&2; }
step() { echo; echo -e "${BOLD}${CYAN}── $* ──${NC}"; }
config_step() { [ "$ASSUME_YES" = "1" ] || step "$*"; }
bool_word() { if [ "$1" = "1" ]; then echo true; else echo false; fi; }

ask_yn() {   # $1 prompt, $2 default (y/n) ; returns 0 on yes
    local prompt="$1" def="${2:-y}" ans hint
    if [ "$ASSUME_YES" = "1" ]; then
        case "$def" in y|Y) return 0 ;; *) return 1 ;; esac
    fi
    case "$def" in
        y|Y) hint="[Y/n]" ;;
        *)   hint="[y/N]" ;;
    esac
    while true; do
        if ! read -rp "$(echo -e "${CYAN}$prompt $hint: ${NC}")" ans; then
            return 1
        fi
        ans="${ans:-$def}"
        case "$ans" in
            [Yy]|[Yy][Ee][Ss]) return 0 ;;
            [Nn]|[Nn][Oo])     return 1 ;;
            *) warn "Please answer yes or no." ;;
        esac
    done
}

ask_value() {   # $1 prompt, $2 default ; result in REPLY
    local prompt="$1" def="$2" ans
    if [ "$ASSUME_YES" = "1" ]; then
        REPLY="$def"
        return 0
    fi
    read -rp "$(echo -e "${CYAN}$prompt [${def}]: ${NC}")" ans || ans=""
    REPLY="${ans:-$def}"
}

ask_int() {   # $1 prompt, $2 default, $3 min ; result in REPLY
    local prompt="$1" def="$2" min="${3:-1}" ans
    if [ "$ASSUME_YES" = "1" ]; then
        REPLY="$def"
        return 0
    fi
    while true; do
        ask_value "$prompt" "$def"
        ans="$REPLY"
        case "$ans" in
            ''|*[!0-9]*) warn "Enter a whole number."; continue ;;
        esac
        if [ "$ans" -lt "$min" ]; then
            warn "Value must be at least $min."
            continue
        fi
        REPLY="$ans"
        return 0
    done
}

normalize_path() {
    local p="$1"
    p="${p/#\~/$HOME_DIR}"
    while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
    echo "$p"
}

pkg_installed() { dpkg -s "$1" >/dev/null 2>&1; }
pkg_version() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true; }
jdk_version_short() {
    [ -x "$1/bin/java" ] || return 0
    "$1/bin/java" -version 2>&1 | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -n1
}

ASSUME_YES=0; BUILD_AAPT2=0; DO_SDK=1
for a in "$@"; do
    case "$a" in
        -y|--yes)      ASSUME_YES=1 ;;
        --build-aapt2) BUILD_AAPT2=1 ;;
        --no-sdk)      DO_SDK=0 ;;
        --help|-h)     sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) err "unknown flag: $a"; exit 1 ;;
    esac
done

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
HOME_DIR="${HOME:-/data/data/com.termux/files/home}"
DEFAULT_PREFIX="/data/data/com.termux/files/usr"
DEFAULT_HOME="/data/data/com.termux/files/home"
SDK_DIR="$HOME_DIR/android-sdk"
STUDIO_DIR="$HOME_DIR/.studio"
TUI_PATH="$HOME_DIR/termux_studio.py"
GRADLE_PROPS="$HOME_DIR/.gradle/gradle.properties"
BASHRC="$HOME_DIR/.bashrc"
JVM_DIR="$PREFIX/lib/jvm"
ARCH="$(uname -m)"

MEM_MB="$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || true)"
[ -n "$MEM_MB" ] || MEM_MB=4096
CORES="$(nproc 2>/dev/null || true)"
[ -n "$CORES" ] || CORES=4
DEFAULT_GRADLE_HEAP=$(( MEM_MB / 4 )); [ "$DEFAULT_GRADLE_HEAP" -gt 4096 ] && DEFAULT_GRADLE_HEAP=4096
[ "$DEFAULT_GRADLE_HEAP" -lt 1536 ] && DEFAULT_GRADLE_HEAP=1536
DEFAULT_KOTLIN_HEAP=$(( DEFAULT_GRADLE_HEAP / 2 )); [ "$DEFAULT_KOTLIN_HEAP" -lt 1024 ] && DEFAULT_KOTLIN_HEAP=1024

# ----------------------------------------------------------------- package choices
DEFAULT_PKGS=(openjdk-21 openjdk-17 gradle aapt2 d8 apksigner android-tools termux-api git curl python which file)
BUILD_AAPT2_PKGS=(clang cmake ninja binutils protobuf libexpat zlib)
OPTIONAL_PKGS=(openjdk-25 openjdk-11)
PKG_LIST=("${DEFAULT_PKGS[@]}" "${BUILD_AAPT2_PKGS[@]}" "${OPTIONAL_PKGS[@]}")
declare -A PKG_SELECTED=()
declare -A PKG_INSTALLED=()
declare -A PKG_VERSION=()
SELECTED_PKGS=()
PKGS_MISSING=()
DO_PKG_UPDATE=0; DO_PKG_UPGRADE=0

reset_pkg_defaults() {
    local p
    for p in "${DEFAULT_PKGS[@]}"; do PKG_SELECTED[$p]=1; done
    for p in "${BUILD_AAPT2_PKGS[@]}"; do PKG_SELECTED[$p]="$BUILD_AAPT2"; done
    for p in "${OPTIONAL_PKGS[@]}"; do PKG_SELECTED[$p]=0; done
}

pkg_scan_state() {
    local p ver
    for p in "${PKG_LIST[@]}"; do
        if pkg_installed "$p"; then
            PKG_INSTALLED[$p]=1
            ver="$(pkg_version "$p")"
            PKG_VERSION[$p]="$ver"
        else
            PKG_INSTALLED[$p]=0
            PKG_VERSION[$p]=""
        fi
    done
}

# ----------------------------------------------------------------- SDK choices
SDK_MANIFEST_URL="https://raw.githubusercontent.com/AndroidIDEOfficial/androidide-tools/main/manifest.json"
BOOT_KEYS=(android_sdk cmdline_tools build_tools platform_tools)
BOOT_LABELS=(
    "android-sdk (platforms 34/35 base archive)"
    "cmdline-tools (sdkmanager/avdmanager)"
    "build-tools 34.0.4 (aarch64 bootstrap)"
    "platform-tools 34.0.4 (aarch64 bootstrap)"
)
SDK_MGR_PKGS=("platform-tools" "platforms;android-36" "platforms;android-37" "build-tools;36.0.0")
declare -A BOOT_SEL=()
MGR_SEL=(1 1 1 1)
SDK_EXTRA_PKGS=()
DO_LICENSES=0

sdk_boot_installed() {
    case "$1" in
        android_sdk)    [ -e "$SDK_DIR/platforms/android-34/android.jar" ] || [ -e "$SDK_DIR/platforms/android-35/android.jar" ] ;;
        cmdline_tools)  [ -x "$SDK_DIR/cmdline-tools/latest/bin/sdkmanager" ] ;;
        build_tools)    [ -d "$SDK_DIR/build-tools/34.0.4" ] ;;
        platform_tools) [ -d "$SDK_DIR/platform-tools" ] ;;
        *) return 1 ;;
    esac
}

sdk_mgr_installed() {
    case "$1" in
        platform-tools)        [ -d "$SDK_DIR/platform-tools" ] ;;
        "platforms;android-36") [ -f "$SDK_DIR/platforms/android-36/android.jar" ] ;;
        "platforms;android-37") [ -f "$SDK_DIR/platforms/android-37/android.jar" ] || [ -f "$SDK_DIR/platforms/android-37.0/android.jar" ] ;;
        "build-tools;36.0.0")   [ -d "$SDK_DIR/build-tools/36.0.0" ] ;;
        *) return 1 ;;
    esac
}

reset_sdk_boot_defaults() {
    local key
    for key in "${BOOT_KEYS[@]}"; do
        if sdk_boot_installed "$key"; then
            BOOT_SEL[$key]=0
        elif { [ "$key" = "build_tools" ] || [ "$key" = "platform_tools" ]; } && [ "$ARCH" != "aarch64" ]; then
            BOOT_SEL[$key]=0
        else
            BOOT_SEL[$key]=1
        fi
    done
}

# ----------------------------------------------------------------- aapt2 choices
AAPT2_MODE="prebuilt"
AAPT2_BT_DIR="$SDK_DIR/build-tools/36.0.0"
AAPT2_OVERLAY_34=1

# ----------------------------------------------------------------- deploy choices
DEPLOY_KEYS=(studio wadb studio_new studio_compat shizuku_bridge termux_studio)
declare -A DEPLOY_SEL=()
SELECTED_DEPLOY=()

deploy_label() {
    case "$1" in
        studio)         echo "studio CLI -> $PREFIX/bin/studio" ;;
        wadb)           echo "wadb wrapper -> $PREFIX/bin/wadb" ;;
        studio_new)     echo "project generator -> $STUDIO_DIR/studio_new.py" ;;
        studio_compat)  echo "compatibility adapter -> $STUDIO_DIR/studio_compat.py" ;;
        shizuku_bridge) echo "Shizuku bridge -> $STUDIO_DIR/shizuku_bridge.py" ;;
        termux_studio)  echo "interactive TUI -> $TUI_PATH" ;;
    esac
}

reset_deploy_defaults() {
    local key
    for key in "${DEPLOY_KEYS[@]}"; do DEPLOY_SEL[$key]=1; done
}

collect_selected_deploy() {
    SELECTED_DEPLOY=()
    local key
    for key in "${DEPLOY_KEYS[@]}"; do
        [ "${DEPLOY_SEL[$key]}" = "1" ] && SELECTED_DEPLOY+=("$key")
    done
}

# ----------------------------------------------------------------- gradle choices
WRITE_GRADLE_PROPS=0
BACKUP_GRADLE_PROPS=0
GRADLE_JDK=""
GRADLE_HEAP_MB="$DEFAULT_GRADLE_HEAP"
KOTLIN_HEAP_MB="$DEFAULT_KOTLIN_HEAP"
GRADLE_WORKERS="$CORES"
PERF_KEYS=(daemon parallel caching config_cache configure_on_demand kotlin_incremental kotlin_daemon)
declare -A PERF_SEL=()

perf_label() {
    case "$1" in
        daemon)              echo "Gradle daemon" ;;
        parallel)            echo "Parallel builds" ;;
        caching)             echo "Build cache" ;;
        config_cache)        echo "Configuration cache (+ parallel, problems=warn)" ;;
        configure_on_demand) echo "Configure on demand" ;;
        kotlin_incremental)  echo "Incremental Kotlin" ;;
        kotlin_daemon)       echo "Warm Kotlin compile daemon" ;;
    esac
}

reset_perf_defaults() {
    local key
    for key in "${PERF_KEYS[@]}"; do PERF_SEL[$key]=1; done
}

# ----------------------------------------------------------------- shell/doctor choices
UPDATE_BASHRC=0
RUN_DOCTOR=0

# ----------------------------------------------------------------- interactive configuration

configure_paths() {
    config_step "Configure: installation paths"
    if [ "$ASSUME_YES" = "1" ]; then
        return 0
    fi
    info "Press Enter to accept each default. Paths default under \$HOME_DIR/\$PREFIX."
    ask_value "Termux prefix" "$PREFIX"; PREFIX="$(normalize_path "$REPLY")"
    ask_value "Home directory" "$HOME_DIR"; HOME_DIR="$(normalize_path "$REPLY")"
    local def
    def="$HOME_DIR/android-sdk"
    ask_value "Android SDK directory" "$def"; SDK_DIR="$(normalize_path "$REPLY")"
    def="$HOME_DIR/.studio"
    ask_value "Studio helper directory" "$def"; STUDIO_DIR="$(normalize_path "$REPLY")"
    def="$HOME_DIR/termux_studio.py"
    ask_value "TUI script path" "$def"; TUI_PATH="$(normalize_path "$REPLY")"
    def="$HOME_DIR/.gradle/gradle.properties"
    ask_value "gradle.properties path" "$def"; GRADLE_PROPS="$(normalize_path "$REPLY")"
    def="$HOME_DIR/.bashrc"
    ask_value "Shell rc file" "$def"; BASHRC="$(normalize_path "$REPLY")"
    def="$PREFIX/lib/jvm"
    ask_value "JVM directory" "$def"; JVM_DIR="$(normalize_path "$REPLY")"

    if [ "$PREFIX" != "$DEFAULT_PREFIX" ] || [ "$HOME_DIR" != "$DEFAULT_HOME" ] ||
       [ "$STUDIO_DIR" != "$DEFAULT_HOME/.studio" ] || [ "$TUI_PATH" != "$DEFAULT_HOME/termux_studio.py" ] ||
       [ "$GRADLE_PROPS" != "$DEFAULT_HOME/.gradle/gradle.properties" ] || [ "$JVM_DIR" != "$DEFAULT_PREFIX/lib/jvm" ]; then
        warn "Non-default runtime paths selected. bin/studio hardcodes ~/.studio, ~/termux_studio.py, ~/.gradle/gradle.properties, and Termux's JVM directory; keep defaults or update the CLI paths to match."
    fi
}

configure_packages() {
    config_step "Configure: Termux packages"
    reset_pkg_defaults
    pkg_scan_state

    if [ "$ASSUME_YES" != "1" ]; then
        local i p mark status ver choice tok
        while true; do
            echo "Select packages to install:"
            for i in "${!PKG_LIST[@]}"; do
                p="${PKG_LIST[$i]}"
                if [ "$p" = "${BUILD_AAPT2_PKGS[0]}" ]; then
                    echo -e "  ${CYAN}AAPT2 source-build dependencies:${NC}"
                elif [ "$p" = "${OPTIONAL_PKGS[0]}" ]; then
                    echo -e "  ${CYAN}Optional extra JDKs:${NC}"
                fi
                mark=" "; [ "${PKG_SELECTED[$p]}" = "1" ] && mark="x"
                if [ "${PKG_INSTALLED[$p]}" = "1" ]; then
                    ver="${PKG_VERSION[$p]}"
                    if [ -n "$ver" ]; then status="installed $ver"; else status="installed"; fi
                else
                    status="not installed"
                fi
                [ "$p" = "openjdk-11" ] && status="$status; TUR repo"
                printf '  %2d. [%s] %-14s (%s)\n' "$((i+1))" "$mark" "$p" "$status"
            done
            echo "  Toggle: numbers (e.g. 1 3), a=all, n=none, d=defaults, b=aapt2 deps, Enter=done"
            read -rp "$(echo -e "${CYAN}Selection: ${NC}")" choice || choice=""
            choice="${choice//,/ }"
            case "$choice" in
                "") break ;;
                [aA]) for p in "${PKG_LIST[@]}"; do PKG_SELECTED[$p]=1; done ;;
                [nN]) for p in "${PKG_LIST[@]}"; do PKG_SELECTED[$p]=0; done ;;
                [dD]) reset_pkg_defaults ;;
                [bB]) for p in "${BUILD_AAPT2_PKGS[@]}"; do PKG_SELECTED[$p]=1; done ;;
                *)
                    for tok in $choice; do
                        tok="${tok%,}"
                        if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#PKG_LIST[@]}" ]; then
                            p="${PKG_LIST[$((tok-1))]}"
                            PKG_SELECTED[$p]=$((1 - PKG_SELECTED[$p]))
                        else
                            warn "Ignoring invalid package number: $tok"
                        fi
                    done
                    ;;
            esac
        done
    fi

    SELECTED_PKGS=()
    local p
    for p in "${PKG_LIST[@]}"; do
        [ "${PKG_SELECTED[$p]}" = "1" ] && SELECTED_PKGS+=("$p")
    done

    PKGS_MISSING=()
    for p in "${SELECTED_PKGS[@]}"; do
        [ "${PKG_INSTALLED[$p]}" = "1" ] || PKGS_MISSING+=("$p")
    done

    DO_PKG_UPDATE=0; DO_PKG_UPGRADE=0
    if [ "${#SELECTED_PKGS[@]}" -gt 0 ]; then
        if [ "$ASSUME_YES" = "1" ]; then
            if [ "${#PKGS_MISSING[@]}" -gt 0 ]; then DO_PKG_UPDATE=1; DO_PKG_UPGRADE=1; fi
        elif [ "${#PKGS_MISSING[@]}" -gt 0 ]; then
            ask_yn "Run 'pkg update' before installing?" y && DO_PKG_UPDATE=1 || DO_PKG_UPDATE=0
            ask_yn "Run 'pkg upgrade' before installing?" n && DO_PKG_UPGRADE=1 || DO_PKG_UPGRADE=0
        else
            ask_yn "Run 'pkg update' anyway?" n && DO_PKG_UPDATE=1 || DO_PKG_UPDATE=0
            ask_yn "Run 'pkg upgrade' anyway?" n && DO_PKG_UPGRADE=1 || DO_PKG_UPGRADE=0
        fi
    fi
}

configure_sdk() {
    config_step "Configure: Android SDK"
    if [ "$ASSUME_YES" != "1" ]; then
        local def="n"; [ "$DO_SDK" = "1" ] && def="y"
        if ask_yn "Set up the Android SDK?" "$def"; then DO_SDK=1; else DO_SDK=0; fi
    fi
    if [ "$DO_SDK" != "1" ]; then
        info "Android SDK setup disabled"
        return 0
    fi

    reset_sdk_boot_defaults
    MGR_SEL=(1 1 1 1)
    SDK_EXTRA_PKGS=()
    DO_LICENSES=0

    if [ "$ASSUME_YES" = "1" ]; then
        DO_LICENSES=1
        return 0
    fi

    local i key pkg mark status choice tok idx total offset
    offset="${#BOOT_KEYS[@]}"
    total=$(( ${#BOOT_KEYS[@]} + ${#SDK_MGR_PKGS[@]} ))
    while true; do
        echo "Select Android SDK components:"
        for i in "${!BOOT_KEYS[@]}"; do
            key="${BOOT_KEYS[$i]}"
            mark=" "; [ "${BOOT_SEL[$key]}" = "1" ] && mark="x"
            if sdk_boot_installed "$key"; then status="installed"; else status="not installed"; fi
            if { [ "$key" = "build_tools" ] || [ "$key" = "platform_tools" ]; } && [ "$ARCH" != "aarch64" ]; then
                status="$status; aarch64-only"
            fi
            printf '  %2d. [%s] %s  (%s)\n' "$((i+1))" "$mark" "${BOOT_LABELS[$i]}" "$status"
        done
        echo -e "  ${CYAN}sdkmanager packages:${NC}"
        for i in "${!SDK_MGR_PKGS[@]}"; do
            pkg="${SDK_MGR_PKGS[$i]}"
            idx=$((offset + i + 1))
            mark=" "; [ "${MGR_SEL[$i]}" = "1" ] && mark="x"
            if sdk_mgr_installed "$pkg"; then status="installed"; else status="not installed"; fi
            printf '  %2d. [%s] %s  (%s)\n' "$idx" "$mark" "$pkg" "$status"
        done
        echo "  Toggle: numbers, a=all, n=none, d=defaults, Enter=done"
        read -rp "$(echo -e "${CYAN}Selection: ${NC}")" choice || choice=""
        choice="${choice//,/ }"
        case "$choice" in
            "") break ;;
            [aA])
                for key in "${BOOT_KEYS[@]}"; do BOOT_SEL[$key]=1; done
                MGR_SEL=(1 1 1 1)
                ;;
            [nN])
                for key in "${BOOT_KEYS[@]}"; do BOOT_SEL[$key]=0; done
                MGR_SEL=(0 0 0 0)
                ;;
            [dD])
                reset_sdk_boot_defaults
                MGR_SEL=(1 1 1 1)
                ;;
            *)
                for tok in $choice; do
                    tok="${tok%,}"
                    if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "$total" ]; then
                        if [ "$tok" -le "${#BOOT_KEYS[@]}" ]; then
                            key="${BOOT_KEYS[$((tok-1))]}"
                            BOOT_SEL[$key]=$((1 - BOOT_SEL[$key]))
                        else
                            idx=$((tok - offset - 1))
                            MGR_SEL[$idx]=$((1 - MGR_SEL[$idx]))
                        fi
                    else
                        warn "Ignoring invalid SDK component number: $tok"
                    fi
                done
                ;;
        esac
    done

    ask_yn "Accept Android SDK licenses and write license files?" y && DO_LICENSES=1 || DO_LICENSES=0
    ask_value "Extra sdkmanager packages (space-separated, blank for none)" ""
    if [ -n "$REPLY" ]; then read -ra SDK_EXTRA_PKGS <<< "$REPLY"; else SDK_EXTRA_PKGS=(); fi
}

configure_aapt2() {
    config_step "Configure: native aapt2"
    local default_choice=1 choice
    [ "$BUILD_AAPT2" = "1" ] && default_choice=2
    choice="$default_choice"
    if [ "$ASSUME_YES" != "1" ]; then
        echo "  1) Install shipped prebuilt aarch64 aapt2"
        echo "  2) Stage AOSP source-build scripts + install prebuilt fallback"
        echo "  3) Skip aapt2 setup"
        while true; do
            ask_value "Choose aapt2 option" "$default_choice"
            case "$REPLY" in
                1|2|3) choice="$REPLY"; break ;;
                *) warn "Enter 1, 2, or 3." ;;
            esac
        done
    fi
    case "$choice" in
        2) AAPT2_MODE="source" ;;
        3) AAPT2_MODE="skip" ;;
        *) AAPT2_MODE="prebuilt" ;;
    esac
    if [ "$AAPT2_MODE" = "skip" ]; then
        AAPT2_BT_DIR=""
        AAPT2_OVERLAY_34=0
        return 0
    fi
    local def_bt="$SDK_DIR/build-tools/36.0.0"
    if [ "$ASSUME_YES" = "1" ]; then
        AAPT2_BT_DIR="$def_bt"
        AAPT2_OVERLAY_34=1
    else
        ask_value "Build-tools directory for aapt2" "$def_bt"
        AAPT2_BT_DIR="$(normalize_path "$REPLY")"
        ask_yn "Also overlay into existing build-tools/34.0.4 if present?" y && AAPT2_OVERLAY_34=1 || AAPT2_OVERLAY_34=0
    fi
}

configure_deploy() {
    config_step "Configure: studio toolchain deployment"
    reset_deploy_defaults
    if [ "$ASSUME_YES" != "1" ]; then
        local i key mark choice tok
        while true; do
            echo "Select studio files to deploy:"
            for i in "${!DEPLOY_KEYS[@]}"; do
                key="${DEPLOY_KEYS[$i]}"
                mark=" "; [ "${DEPLOY_SEL[$key]}" = "1" ] && mark="x"
                printf '  %2d. [%s] %s\n' "$((i+1))" "$mark" "$(deploy_label "$key")"
            done
            echo "  Toggle: numbers, a=all, n=none, d=defaults, Enter=done"
            read -rp "$(echo -e "${CYAN}Selection: ${NC}")" choice || choice=""
            choice="${choice//,/ }"
            case "$choice" in
                "") break ;;
                [aA]) for key in "${DEPLOY_KEYS[@]}"; do DEPLOY_SEL[$key]=1; done ;;
                [nN]) for key in "${DEPLOY_KEYS[@]}"; do DEPLOY_SEL[$key]=0; done ;;
                [dD]) reset_deploy_defaults ;;
                *)
                    for tok in $choice; do
                        tok="${tok%,}"
                        if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#DEPLOY_KEYS[@]}" ]; then
                            key="${DEPLOY_KEYS[$((tok-1))]}"
                            DEPLOY_SEL[$key]=$((1 - DEPLOY_SEL[$key]))
                        else
                            warn "Ignoring invalid deploy number: $tok"
                        fi
                    done
                    ;;
            esac
        done
    fi
    collect_selected_deploy
}

configure_gradle_props() {
    config_step "Configure: gradle.properties"
    WRITE_GRADLE_PROPS=0
    BACKUP_GRADLE_PROPS=0
    GRADLE_JDK=""
    GRADLE_HEAP_MB="$DEFAULT_GRADLE_HEAP"
    KOTLIN_HEAP_MB="$DEFAULT_KOTLIN_HEAP"
    GRADLE_WORKERS="$CORES"
    reset_perf_defaults

    if [ "$ASSUME_YES" = "1" ]; then
        WRITE_GRADLE_PROPS=1
        BACKUP_GRADLE_PROPS=1
        GRADLE_JDK="$JVM_DIR/java-21-openjdk"
        return 0
    fi

    if ! ask_yn "Write $GRADLE_PROPS with Termux build settings?" y; then
        info "gradle.properties write skipped"
        return 0
    fi
    WRITE_GRADLE_PROPS=1
    if [ -f "$GRADLE_PROPS" ]; then
        ask_yn "Back up existing file before overwrite?" y && BACKUP_GRADLE_PROPS=1 || BACKUP_GRADLE_PROPS=0
    else
        BACKUP_GRADLE_PROPS=0
    fi

    local default_jdk="$JVM_DIR/java-21-openjdk" default_idx=""
    local jdks=() d i ver ans
    for d in "$JVM_DIR"/java-*-openjdk; do
        [ -x "$d/bin/java" ] || continue
        jdks+=("$d")
    done
    if [ "${#jdks[@]}" -gt 0 ]; then
        for i in "${!jdks[@]}"; do
            [ "${jdks[$i]}" = "$default_jdk" ] && default_idx="$i"
        done
        [ -n "$default_idx" ] || default_idx=$(( ${#jdks[@]} - 1 ))
        echo "Detected JDKs:"
        for i in "${!jdks[@]}"; do
            ver="$(jdk_version_short "${jdks[$i]}" 2>/dev/null || true)"
            printf '  %d. %s%s\n' "$((i+1))" "${jdks[$i]}" "${ver:+ ($ver)}"
        done
        while true; do
            ask_value "Default build JDK (number or path)" "$((default_idx+1))"
            ans="$REPLY"
            if [[ "$ans" =~ ^[0-9]+$ ]] && [ "$ans" -ge 1 ] && [ "$ans" -le "${#jdks[@]}" ]; then
                GRADLE_JDK="${jdks[$((ans-1))]}"
                break
            fi
            ans="$(normalize_path "$ans")"
            if [ -x "$ans/bin/java" ] || [ "$ans" = "$default_jdk" ]; then
                GRADLE_JDK="$ans"
                break
            fi
            warn "JDK not found: $ans"
        done
    else
        ask_value "Default build JDK path" "$default_jdk"
        GRADLE_JDK="$(normalize_path "$REPLY")"
        [ -x "$GRADLE_JDK/bin/java" ] || warn "JDK not found at $GRADLE_JDK (path still written to gradle.properties)"
    fi

    ask_int "Gradle heap (MB)" "$DEFAULT_GRADLE_HEAP" 512
    GRADLE_HEAP_MB="$REPLY"
    ask_int "Kotlin daemon heap (MB)" "$DEFAULT_KOTLIN_HEAP" 512
    KOTLIN_HEAP_MB="$REPLY"
    ask_int "Max Gradle workers" "$CORES" 1
    GRADLE_WORKERS="$REPLY"

    local key mark choice tok
    while true; do
        echo "Select gradle.properties performance flags:"
        for i in "${!PERF_KEYS[@]}"; do
            key="${PERF_KEYS[$i]}"
            mark=" "; [ "${PERF_SEL[$key]}" = "1" ] && mark="x"
            printf '  %2d. [%s] %s\n' "$((i+1))" "$mark" "$(perf_label "$key")"
        done
        echo "  Toggle: numbers, a=all, n=none, d=defaults, Enter=done"
        read -rp "$(echo -e "${CYAN}Selection: ${NC}")" choice || choice=""
        choice="${choice//,/ }"
        case "$choice" in
            "") break ;;
            [aA]) for key in "${PERF_KEYS[@]}"; do PERF_SEL[$key]=1; done ;;
            [nN]) for key in "${PERF_KEYS[@]}"; do PERF_SEL[$key]=0; done ;;
            [dD]) reset_perf_defaults ;;
            *)
                for tok in $choice; do
                    tok="${tok%,}"
                    if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#PERF_KEYS[@]}" ]; then
                        key="${PERF_KEYS[$((tok-1))]}"
                        PERF_SEL[$key]=$((1 - PERF_SEL[$key]))
                    else
                        warn "Ignoring invalid flag number: $tok"
                    fi
                done
                ;;
        esac
    done
}

configure_bashrc() {
    config_step "Configure: shell environment"
    if [ "$ASSUME_YES" = "1" ]; then
        UPDATE_BASHRC=1
        return 0
    fi
    if ask_yn "Append Android SDK environment variables to $BASHRC?" y; then
        UPDATE_BASHRC=1
    else
        UPDATE_BASHRC=0
    fi
}

configure_doctor() {
    config_step "Configure: verification"
    if [ "$ASSUME_YES" = "1" ]; then
        RUN_DOCTOR=1
        return 0
    fi
    if ask_yn "Run 'studio doctor' after installation?" y; then
        RUN_DOCTOR=1
    else
        RUN_DOCTOR=0
    fi
}

print_summary() {
    step "Installation summary"
    echo -e "  ${BOLD}Paths:${NC}"
    printf '    PREFIX=%s\n    HOME_DIR=%s\n    SDK_DIR=%s\n    STUDIO_DIR=%s\n    TUI_PATH=%s\n    GRADLE_PROPS=%s\n    BASHRC=%s\n    JVM_DIR=%s\n' \
        "$PREFIX" "$HOME_DIR" "$SDK_DIR" "$STUDIO_DIR" "$TUI_PATH" "$GRADLE_PROPS" "$BASHRC" "$JVM_DIR"

    local pkg_str="${SELECTED_PKGS[*]}"; [ -n "$pkg_str" ] || pkg_str="(none)"
    echo -e "  ${BOLD}Packages:${NC} $pkg_str"
    echo "    pkg update: $(bool_word "$DO_PKG_UPDATE"), pkg upgrade: $(bool_word "$DO_PKG_UPGRADE")"

    if [ "$DO_SDK" = "1" ]; then
        local boot_str="" mgr_str="" key i
        for key in "${BOOT_KEYS[@]}"; do
            [ "${BOOT_SEL[$key]}" = "1" ] && boot_str+="${boot_str:+, }$key"
        done
        [ -n "$boot_str" ] || boot_str="(none)"
        for i in "${!SDK_MGR_PKGS[@]}"; do
            [ "${MGR_SEL[$i]}" = "1" ] && mgr_str+="${mgr_str:+, }${SDK_MGR_PKGS[$i]}"
        done
        for key in "${SDK_EXTRA_PKGS[@]}"; do mgr_str+="${mgr_str:+, }$key"; done
        [ -n "$mgr_str" ] || mgr_str="(none)"
        echo -e "  ${BOLD}SDK:${NC} enabled; bootstrap: $boot_str; sdkmanager: $mgr_str; licenses: $(bool_word "$DO_LICENSES")"
    else
        echo -e "  ${BOLD}SDK:${NC} disabled"
    fi

    if [ "$AAPT2_MODE" = "skip" ]; then
        echo -e "  ${BOLD}aapt2:${NC} skipped"
    else
        echo -e "  ${BOLD}aapt2:${NC} $AAPT2_MODE -> $AAPT2_BT_DIR/aapt2 (overlay 34.0.4: $(bool_word "$AAPT2_OVERLAY_34"))"
    fi

    local deploy_str="" key
    for key in "${SELECTED_DEPLOY[@]}"; do deploy_str+="${deploy_str:+, }$(deploy_label "$key")"; done
    [ -n "$deploy_str" ] || deploy_str="(none)"
    echo -e "  ${BOLD}Deploy:${NC} $deploy_str"

    if [ "$WRITE_GRADLE_PROPS" = "1" ]; then
        local perf_str=""
        for key in "${PERF_KEYS[@]}"; do
            [ "${PERF_SEL[$key]}" = "1" ] && perf_str+="${perf_str:+, }$key"
        done
        [ -n "$perf_str" ] || perf_str="(none)"
        echo -e "  ${BOLD}gradle.properties:${NC} write=yes, backup=$(bool_word "$BACKUP_GRADLE_PROPS"), JDK=$GRADLE_JDK, heap=${GRADLE_HEAP_MB}m, kotlin_heap=${KOTLIN_HEAP_MB}m, workers=$GRADLE_WORKERS, flags=$perf_str"
    else
        echo -e "  ${BOLD}gradle.properties:${NC} write=no"
    fi

    echo -e "  ${BOLD}.bashrc:${NC} $(bool_word "$UPDATE_BASHRC"); ${BOLD}doctor:${NC} $(bool_word "$RUN_DOCTOR")"
}

# ----------------------------------------------------------------- apply actions

grab() {   # name url destdir
    local name="$1" url="$2" dest="$3" f="$HOME_DIR/$1.tar.xz"
    [ -z "$url" ] && { warn "no URL for $name (skipping)"; return 1; }
    info "downloading $name…"
    curl -L --connect-timeout 15 --retry 5 -o "$f" "$url" || { warn "download $name failed"; return 1; }
    mkdir -p "$dest"
    if tar xJf "$f" -C "$dest"; then
        rm -f "$f"
        ok "$name installed"
    else
        warn "extract $name failed"
        return 1
    fi
}

apply_packages() {
    step "1/6  Installing Termux packages"
    if [ "${#SELECTED_PKGS[@]}" -eq 0 ]; then
        info "no packages selected; skipping package stage"
        return 0
    fi
    local missing=() p
    for p in "${SELECTED_PKGS[@]}"; do
        pkg_installed "$p" || missing+=("$p")
    done
    if [ "$DO_PKG_UPDATE" = "1" ]; then
        info "updating package lists…"
        pkg update -y || warn "pkg update had warnings (continuing)"
    fi
    if [ "$DO_PKG_UPGRADE" = "1" ]; then
        info "upgrading installed packages…"
        pkg upgrade -y || warn "pkg upgrade had warnings (continuing)"
    fi
    if [ "${#missing[@]}" -gt 0 ]; then
        info "installing: ${missing[*]}"
        pkg install -y "${missing[@]}" || { err "package installation failed"; return 1; }
    else
        info "selected packages already installed; skipping pkg install"
    fi
    ok "packages ready"
}

apply_sdk() {
    if [ "$DO_SDK" != "1" ]; then
        step "2/6  Skipping SDK setup"
        info "Android SDK setup disabled"
        return 0
    fi
    step "2/6  Setting up the Android SDK"
    mkdir -p "$HOME_DIR" "$SDK_DIR"

    local boot_selected=() key url manifest
    for key in "${BOOT_KEYS[@]}"; do
        [ "${BOOT_SEL[$key]}" = "1" ] && boot_selected+=("$key")
    done
    if [ "${#boot_selected[@]}" -gt 0 ]; then
        info "fetching AndroidIDE tools manifest (prebuilt aarch64 SDK pieces)…"
        manifest="$(curl -sL "$SDK_MANIFEST_URL")"
        for key in "${boot_selected[@]}"; do
            case "$key" in
                android_sdk)
                    url="$(echo "$manifest" | grep -o '"android_sdk": *"[^"]*"' | cut -d'"' -f4)"
                    grab "android-sdk" "$url" "$HOME_DIR" || true
                    ;;
                cmdline_tools)
                    url="$(echo "$manifest" | grep -o '"cmdline_tools": *"[^"]*"' | cut -d'"' -f4)"
                    grab "cmdline-tools" "$url" "$SDK_DIR" || true
                    ;;
                build_tools)
                    if [ "$ARCH" = "aarch64" ]; then
                        url="$(echo "$manifest" | grep -o '"_34_0_4": *"[^"]*build-tools[^"]*aarch64[^"]*"' | head -1 | cut -d'"' -f4)"
                        grab "build-tools" "$url" "$SDK_DIR" || true
                    else
                        warn "build-tools bootstrap is aarch64-only; skipping on $ARCH"
                    fi
                    ;;
                platform_tools)
                    if [ "$ARCH" = "aarch64" ]; then
                        url="$(echo "$manifest" | grep -o '"_34_0_4": *"[^"]*platform-tools[^"]*aarch64[^"]*"' | head -1 | cut -d'"' -f4)"
                        grab "platform-tools" "$url" "$SDK_DIR" || true
                    else
                        warn "platform-tools bootstrap is aarch64-only; skipping on $ARCH"
                    fi
                    ;;
            esac
        done
    fi

    if [ "$DO_LICENSES" = "1" ]; then
        mkdir -p "$SDK_DIR/licenses"
        printf '\n24333f8a63b6825ea9c5514f83c2829b004d1fee\n' > "$SDK_DIR/licenses/android-sdk-license"
        printf '\n84831b9409646a918e30573bab4c9c91346d8abd\n' > "$SDK_DIR/licenses/android-sdk-preview-license"
        if [ -d "$SDK_DIR/cmdline-tools" ]; then
            find "$SDK_DIR/cmdline-tools" -type f \( -name 'sdkmanager' -o -name 'avdmanager' \) 2>/dev/null \
                | while read -r f; do termux-fix-shebang "$f" 2>/dev/null || true; done
        fi
    fi

    local mgr_selected=() i pkg sm
    for i in "${!SDK_MGR_PKGS[@]}"; do
        [ "${MGR_SEL[$i]}" = "1" ] && mgr_selected+=("${SDK_MGR_PKGS[$i]}")
    done
    mgr_selected+=("${SDK_EXTRA_PKGS[@]}")
    sm="$SDK_DIR/cmdline-tools/latest/bin/sdkmanager"
    if [ -x "$sm" ]; then
        export ANDROID_HOME="$SDK_DIR" ANDROID_SDK_ROOT="$SDK_DIR" JAVA_OPTS="-Djava.net.preferIPv4Stack=true"
        if [ "$DO_LICENSES" = "1" ]; then
            yes | "$sm" --licenses >/dev/null 2>&1 || true
        fi
        if [ "${#mgr_selected[@]}" -gt 0 ]; then
            info "ensuring selected SDK packages…"
            for pkg in "${mgr_selected[@]}"; do
                "$sm" "$pkg" >/dev/null 2>&1 && ok "sdk: $pkg" || warn "sdk: $pkg not installed (non-fatal)"
            done
        else
            info "no sdkmanager packages selected"
        fi
    elif [ "${#mgr_selected[@]}" -gt 0 ] || [ "$DO_LICENSES" = "1" ]; then
        warn "sdkmanager not found — platforms/packages not processed"
    fi
    ok "Android SDK ready at $SDK_DIR"
}

install_prebuilt_aapt2() {
    local src="$REPO/prebuilt/aapt2-aarch64"
    [ -f "$src" ] || { err "prebuilt aapt2 missing from repo ($src)"; return 1; }
    mkdir -p "$AAPT2_BT_DIR"
    [ -f "$AAPT2_BT_DIR/aapt2" ] && ! cmp -s "$src" "$AAPT2_BT_DIR/aapt2" && cp -f "$AAPT2_BT_DIR/aapt2" "$AAPT2_BT_DIR/aapt2.orig.bak"
    cp -f "$src" "$AAPT2_BT_DIR/aapt2"; chmod +x "$AAPT2_BT_DIR/aapt2"
    mkdir -p "$PREFIX/bin"
    cp -f "$src" "$PREFIX/bin/aapt2-aosp"; chmod +x "$PREFIX/bin/aapt2-aosp"
    if [ "$AAPT2_OVERLAY_34" = "1" ] && [ -d "$SDK_DIR/build-tools/34.0.4" ]; then
        cp -f "$src" "$SDK_DIR/build-tools/34.0.4/aapt2"
        chmod +x "$SDK_DIR/build-tools/34.0.4/aapt2"
    fi
    ok "aapt2 installed: $AAPT2_BT_DIR/aapt2 ($("$AAPT2_BT_DIR/aapt2" version 2>&1 | head -1))"
}

apply_aapt2() {
    if [ "$AAPT2_MODE" = "skip" ]; then
        step "3/6  Skipping native aapt2"
        info "aapt2 setup disabled"
        return 0
    fi
    step "3/6  Installing the native aarch64 aapt2"
    if [ "$AAPT2_MODE" = "source" ]; then
        info "staging aapt2 source-build scripts (manual build; prebuilt fallback used now)…"
        mkdir -p "$HOME_DIR"
        cp -f "$REPO/aapt2-build/clone_aapt2_src.sh" "$HOME_DIR/clone_aapt2_src.sh"
        cp -f "$REPO/aapt2-build/apply_aapt2_patches.sh" "$HOME_DIR/apply_aapt2_patches.sh"
        chmod +x "$HOME_DIR/clone_aapt2_src.sh" "$HOME_DIR/apply_aapt2_patches.sh"
        warn "Follow the recipe in aapt2-build/ (clone → patch → cmake/ninja). See README 'Rebuilding aapt2'."
        warn "Falling back to the shipped prebuilt for now so the toolchain is usable."
        install_prebuilt_aapt2 || true
    else
        install_prebuilt_aapt2 || return 1
    fi
}

apply_deploy() {
    if [ "${#SELECTED_DEPLOY[@]}" -eq 0 ]; then
        step "4/6  Skipping studio CLI + TUI"
        info "no deployable files selected"
        return 0
    fi
    step "4/6  Installing the studio CLI + TUI"
    local key failed=0
    for key in "${SELECTED_DEPLOY[@]}"; do
        case "$key" in
            studio)
                mkdir -p "$PREFIX/bin"
                install -m 755 "$REPO/bin/studio" "$PREFIX/bin/studio" || failed=1
                ;;
            wadb)
                mkdir -p "$PREFIX/bin"
                install -m 755 "$REPO/bin/wadb" "$PREFIX/bin/wadb" || failed=1
                ;;
            studio_new)
                mkdir -p "$STUDIO_DIR"
                install -m 755 "$REPO/scripts/studio_new.py" "$STUDIO_DIR/studio_new.py" || failed=1
                ;;
            studio_compat)
                mkdir -p "$STUDIO_DIR"
                install -m 644 "$REPO/scripts/studio_compat.py" "$STUDIO_DIR/studio_compat.py" || failed=1
                ;;
            shizuku_bridge)
                mkdir -p "$STUDIO_DIR"
                install -m 755 "$REPO/scripts/shizuku_bridge.py" "$STUDIO_DIR/shizuku_bridge.py" || failed=1
                ;;
            termux_studio)
                mkdir -p "$(dirname "$TUI_PATH")"
                install -m 755 "$REPO/scripts/termux_studio.py" "$TUI_PATH" || failed=1
                ;;
        esac
    done
    [ "$failed" = "0" ] || { err "failed to deploy one or more studio files"; return 1; }
    ok "selected Termux Studio files deployed"
}

apply_gradle_props() {
    if [ "$WRITE_GRADLE_PROPS" != "1" ]; then
        info "gradle.properties write skipped"
        return 0
    fi
    mkdir -p "$(dirname "$GRADLE_PROPS")"
    if [ -f "$GRADLE_PROPS" ] && [ "$BACKUP_GRADLE_PROPS" = "1" ]; then
        cp -f "$GRADLE_PROPS" "$GRADLE_PROPS.bak.$(date +%s)"
        info "backed up existing gradle.properties"
    fi
    {
        echo "# Termux Android Build Configuration — written by termux-studio/install.sh"
        echo
        if [ "$AAPT2_MODE" != "skip" ]; then
            echo "# Self-built native aarch64 aapt2 (parses SDK 35/36/37 resources.arsc, which Termux's"
            echo "# packaged aapt2 cannot). Source/recipe in the termux-studio repo (aapt2-build/)."
            echo "android.aapt2FromMavenOverride=$AAPT2_BT_DIR/aapt2"
            echo
        else
            echo "# aapt2 override skipped during install"
            echo
        fi
        echo "# Force the Gradle daemon onto the selected Termux JDK, overriding any project"
        echo "# gradle/gradle-daemon-jvm.properties (which pins a JetBrains JDK only Studio ships)."
        echo "org.gradle.java.home=$GRADLE_JDK"
        echo
        echo "# Performance tuning for on-device builds (sized for this device: ${MEM_MB} MB RAM, ${CORES} cores)."
        echo "# Persistent warm daemons (studio build runs them with a fixed env) + configuration cache +"
        echo "# a warm Kotlin compile daemon: incremental builds ~4x faster than one-shot --no-daemon."
        echo "org.gradle.daemon=$(bool_word "${PERF_SEL[daemon]}")"
        echo "org.gradle.daemon.idletimeout=1200000"
        echo "org.gradle.parallel=$(bool_word "${PERF_SEL[parallel]}")"
        echo "org.gradle.workers.max=$GRADLE_WORKERS"
        echo "org.gradle.jvmargs=-Xmx${GRADLE_HEAP_MB}m -Xms64m -XX:+UseParallelGC -XX:MaxMetaspaceSize=1g -Dfile.encoding=UTF-8"
        echo "org.gradle.caching=$(bool_word "${PERF_SEL[caching]}")"
        echo "org.gradle.configuration-cache=$(bool_word "${PERF_SEL[config_cache]}")"
        if [ "${PERF_SEL[config_cache]}" = "1" ]; then
            echo "org.gradle.configuration-cache.parallel=true"
            echo "org.gradle.configuration-cache.problems=warn"
        fi
        echo "org.gradle.configureondemand=$(bool_word "${PERF_SEL[configure_on_demand]}")"
        echo "kotlin.incremental=$(bool_word "${PERF_SEL[kotlin_incremental]}")"
        if [ "${PERF_SEL[kotlin_daemon]}" = "1" ]; then
            echo "kotlin.compiler.execution.strategy=daemon"
            echo "kotlin.daemon.jvmargs=-Xmx${KOTLIN_HEAP_MB}m -XX:+UseParallelGC"
        fi
        echo "android.useAndroidX=true"
        echo "systemProp.java.net.preferIPv4Stack=true"
    } > "$GRADLE_PROPS"
    ok "gradle.properties written (${GRADLE_HEAP_MB}m/${GRADLE_WORKERS}-core tuning, JDK $GRADLE_JDK)"
}

apply_bashrc() {
    if [ "$UPDATE_BASHRC" != "1" ]; then
        info ".bashrc update skipped"
        return 0
    fi
    mkdir -p "$(dirname "$BASHRC")"
    touch "$BASHRC"
    if grep -q '# Android SDK Environment (termux-studio)' "$BASHRC"; then
        info "$BASHRC already has the Android env block"
        return 0
    fi
    cat >> "$BASHRC" <<ENVB

# Android SDK Environment (termux-studio)
export ANDROID_HOME="$SDK_DIR"
export ANDROID_SDK_ROOT="$SDK_DIR"
export PATH=\$PATH:\$ANDROID_HOME/cmdline-tools/latest/bin:\$ANDROID_HOME/platform-tools
export JAVA_OPTS="-Djava.net.preferIPv4Stack=true"
# End Android SDK
ENVB
    ok "Android env appended to $BASHRC"
}

apply_config_files() {
    step "5/6  Writing gradle.properties and shell env"
    apply_gradle_props
    apply_bashrc
}

apply_doctor() {
    step "6/6  Verifying with 'studio doctor'"
    if [ "$RUN_DOCTOR" != "1" ]; then
        info "studio doctor skipped"
        return 0
    fi
    if [ ! -x "$PREFIX/bin/studio" ]; then
        warn "studio not deployed at $PREFIX/bin/studio — skipping doctor"
        return 0
    fi
    export ANDROID_HOME="$SDK_DIR" ANDROID_SDK_ROOT="$SDK_DIR"
    "$PREFIX/bin/studio" doctor || true
}

# ----------------------------------------------------------------- main

echo -e "${CYAN}${BOLD}"
echo "════════════════════════════════════════════════"
echo "   Termux Studio — Android build env installer"
echo "════════════════════════════════════════════════"
echo -e "${NC}"
info "repo:    $REPO"
info "arch:    $ARCH"
if [ "$ARCH" != "aarch64" ] && [ "$BUILD_AAPT2" = "0" ]; then
    warn "This device is '$ARCH', but the shipped aapt2 is aarch64-only."
    warn "Re-run with --build-aapt2 (or choose the source option) to handle other architectures."
fi

configure_paths
configure_packages
configure_sdk
configure_aapt2
configure_deploy
configure_gradle_props
configure_bashrc
configure_doctor

if [ "$ASSUME_YES" != "1" ]; then
    print_summary
    echo
    if ! ask_yn "Apply these choices and install?" y; then
        info "cancelled — no changes made"
        exit 0
    fi
fi

apply_packages || exit 1
apply_sdk
apply_aapt2 || exit 1
apply_deploy || exit 1
apply_config_files
apply_doctor

echo
ok "Installation complete."
echo -e "Next:"
if [ "$UPDATE_BASHRC" = "1" ]; then
    echo -e "  ${BOLD}source $BASHRC${NC}"
fi
echo -e "  ${BOLD}studio start${NC}              # interactive TUI"
echo -e "  ${BOLD}studio new \"My App\" --compose --build${NC}"
echo -e "  ${BOLD}studio jdk list${NC}           # 11 / 17 / 21 / 25 available"
