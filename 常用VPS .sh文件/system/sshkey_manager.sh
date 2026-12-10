#!/usr/bin/env bash
# SSH Key Manager. Keep the current SSH session open during configuration changes.
umask 077
set -o pipefail

SSH_CONFIG=/etc/ssh/sshd_config
AUTH_FILE="$HOME/.ssh/authorized_keys"
LOG_FILE=${SSHKEY_MANAGER_LOG:-/var/log/sshkey-manager.log}
BACKUP_DIR=/var/backups/sshkey-manager
TMP_FILES=()
KEY_TMP_DIR=''
KEY_BACKUP_DIR=''
KEY_DEST=''
KEY_TX_ACTIVE=0
LAST_ADDED=0
TX_DIR=''
TX_ACTIVE=0
FW_ADDED=''
SE_ADDED=''
SERVICE=''

say() { printf '%s\n' "$*"; }
fail() { say "[错误] $*" >&2; return 1; }
pause() { read -r -p '按 Enter 返回菜单...' _ || :; }
confirm() { local answer; read -r -p "$1 (输入 YES 确认): " answer && [[ $answer == YES ]]; }
log_event() {
    local event=$1 result=$2 detail=${3:-} log_dir
    if [[ $EUID -eq 0 ]]; then
        log_dir=$(dirname -- "$LOG_FILE") || return 0
        mkdir -p -- "$log_dir" 2>/dev/null || return 0
        [[ ! -L $LOG_FILE && ( ! -e $LOG_FILE || -f $LOG_FILE ) ]] || return 0
        printf '%s\tevent=%s\tuser=%s\tresult=%s\ttx=%s\t%s\n' \
            "$(date -u +%FT%TZ)" "$event" "$(id -un)" "$result" "${TX_DIR##*/}" "$detail" 2>/dev/null >> "$LOG_FILE" || return 0
        chmod 600 "$LOG_FILE" 2>/dev/null || :
    fi
}
cleanup_temp_files() {
    local file
    for file in "${TMP_FILES[@]}"; do
        rm -f -- "$file"
    done
    TMP_FILES=()
}
cleanup() {
    if (( KEY_TX_ACTIVE )); then
        rollback_generated_key || say '[严重] 密钥恢复失败；请检查密钥备份目录。' >&2
    fi
    cleanup_key_temp
    if (( TX_ACTIVE )); then
        say '[警告] 操作中断，正在恢复 SSH 配置。' >&2
        rollback || say '[严重] 自动恢复失败；请使用控制台和备份目录手工恢复。' >&2
    fi
    cleanup_temp_files
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

require_root() { (( EUID == 0 )) || fail '此操作必须以 root 身份运行（sudo bash 脚本路径）。'; }
sync_home_owner() {
    if (( EUID == 0 )); then
        chown --reference="$HOME" -- "$@" || return 1
    fi
}
init_env() {
    [[ ! -L $HOME/.ssh && ! -L $AUTH_FILE ]] || { fail '拒绝操作符号链接形式的 SSH 目录或授权文件。'; return 1; }
    [[ ! -e $AUTH_FILE || -f $AUTH_FILE ]] || { fail '授权文件路径不是普通文件。'; return 1; }
    install -d -m 700 "$HOME/.ssh" || return 1
    [[ -e $AUTH_FILE ]] || ( umask 077; : > "$AUTH_FILE" ) || return 1
    chmod 700 "$HOME/.ssh" && chmod 600 "$AUTH_FILE" || return 1
    sync_home_owner "$HOME/.ssh" "$AUTH_FILE"
}
backup_auth() {
    local b="${AUTH_FILE}.bak.$(date +%Y%m%d%H%M%S).$$"
    cp -p -- "$AUTH_FILE" "$b" && chmod 600 "$b" || return 1
    sync_home_owner "$b" || return 1
    say "授权文件备份：$b"
}
cleanup_key_temp() {
    [[ -n $KEY_TMP_DIR ]] || return 0
    rm -f -- "$KEY_TMP_DIR/sshkey" "$KEY_TMP_DIR/sshkey.pub"
    rmdir -- "$KEY_TMP_DIR" 2>/dev/null || :
    KEY_TMP_DIR=''
}
rollback_generated_key() {
    local ok=0
    (( KEY_TX_ACTIVE )) || return 0
    if [[ -f $KEY_BACKUP_DIR/sshkey ]]; then
        mv -f -- "$KEY_BACKUP_DIR/sshkey" "$KEY_DEST" || ok=1
    elif [[ ! -e $KEY_DEST ]]; then :
    elif (( ! KEY_HAD_PRIV )); then rm -f -- "$KEY_DEST" || ok=1
    fi
    if [[ -f $KEY_BACKUP_DIR/sshkey.pub ]]; then
        mv -f -- "$KEY_BACKUP_DIR/sshkey.pub" "$KEY_DEST.pub" || ok=1
    elif [[ ! -e $KEY_DEST.pub ]]; then :
    elif (( ! KEY_HAD_PUB )); then rm -f -- "$KEY_DEST.pub" || ok=1
    fi
    KEY_TX_ACTIVE=0
    (( ok == 0 )) || { fail "密钥恢复未完成，备份位于 $KEY_BACKUP_DIR"; return 1; }
    rmdir -- "$KEY_BACKUP_DIR" 2>/dev/null || :
}

# Extract key material after optional authorized_keys options. ssh-keygen validates it.
key_data() {
    local line=$1 type blob
    [[ $line != *$'\r'* && $line != *$'\n'* && ${#line} -le 16384 ]] || return 1
    if [[ $line =~ (^|[[:space:]])(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+([A-Za-z0-9+/=]+)($|[[:space:]]) ]]; then
        type=${BASH_REMATCH[2]}; blob=${BASH_REMATCH[4]}
        printf '%s %s\n' "$type" "$blob"
    else
        return 1
    fi
}
key_fingerprint() {
    local line=$1 material output
    # read leaves the CR from CRLF authorized_keys lines in the value.
    line=${line%$'\r'}
    material=$(key_data "$line") || return 1
    printf '%s\n' "$line" | ssh-keygen -lf - -E sha256 >/dev/null 2>&1 || return 1
    output=$(printf '%s\n' "$material" | ssh-keygen -lf - -E sha256 2>/dev/null) || return 1
    [[ $output == *SHA256:* ]] || return 1
    printf '%s\n' "$output" | awk '{print $2}'
}
key_count() {
    local file=${1:-$AUTH_FILE} line count=0
    [[ -f $file ]] || { say 0; return; }
    while IFS= read -r line || [[ -n $line ]]; do
        key_fingerprint "$line" >/dev/null 2>&1 && ((count+=1))
    done < "$file"
    say "$count"
}
list_keys() {
    local line fp n=0
    [[ -f $AUTH_FILE ]] || { say '没有授权文件。'; return; }
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        fp=$(key_fingerprint "$line" 2>/dev/null) || continue
        ((n+=1))
        printf '[%d] %s %s\n' "$n" "$fp" "${line:0:110}"
    done < "$AUTH_FILE"
    ((n)) || say '没有有效的授权公钥。'
}
add_keys() {
    local source=$1 line fp old oldfp added=0 invalid=0 tmp trailing_newline
    local -A fingerprints=() records=()
    LAST_ADDED=0
    init_env || return 1
    tmp=$(mktemp "${AUTH_FILE%/*}/.authorized_keys.XXXXXXXX") || return 1
    TMP_FILES+=("$tmp")
    cp -p -- "$AUTH_FILE" "$tmp" || return 1
    while IFS= read -r old || [[ -n $old ]]; do
        old=${old%$'\r'}
        oldfp=$(key_fingerprint "$old" 2>/dev/null) || continue
        fingerprints[$oldfp]=1
        records[$old]=1
    done < "$tmp"
    # Keep stdin available for the operator's confirmation.
    while IFS= read -r -u 3 line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:blank:]]*(#|$) ]] && continue
        fp=$(key_fingerprint "$line" 2>/dev/null) || { ((invalid+=1)); continue; }
        if [[ ${fingerprints[$fp]+yes} ]]; then
            if [[ ${records[$line]+yes} ]]; then
                say "跳过重复公钥 $fp"
            else
                say "[冲突] $fp 已存在，但授权选项或备注不同；请人工检查。"
            fi
            continue
        fi
        say "来源公钥：$fp ${line:0:100}"
        confirm '确认授权此公钥' || continue
        if (( added == 0 )) && [[ -s $tmp ]]; then
            trailing_newline=$(tail -c 1 -- "$tmp" | wc -l) || return 1
            if (( trailing_newline == 0 )); then printf '\n' >> "$tmp" || return 1; fi
        fi
        printf '%s\n' "$line" >> "$tmp" || return 1
        fingerprints[$fp]=1
        records[$line]=1
        ((added+=1))
    done 3< "$source"
    if (( added )); then
        backup_auth || return 1
        chmod 600 "$tmp" && sync_home_owner "$tmp" && mv -f -- "$tmp" "$AUTH_FILE" || return 1
        LAST_ADDED=$added
        say "已添加 $added 条；当前有效公钥 $(key_count) 条。"
        log_event add_key success "count=$added"
    fi
    (( invalid )) && say "已拒绝 $invalid 条无效记录。"
    (( added || invalid == 0 ))
}
delete_key() {
    local line fp n=0 selected=0 answer tmp
    init_env || return 1
    list_keys
    read -r -p '删除编号（0 取消）：' answer || return 1
    [[ $answer =~ ^[0-9]{1,9}$ ]] || { fail '请输入有效的公钥编号。'; return 1; }
    answer=$((10#$answer))
    (( answer > 0 )) || return 0
    tmp=$(mktemp "${AUTH_FILE%/*}/.authorized_keys.XXXXXXXX") || return 1
    TMP_FILES+=("$tmp")
    while IFS= read -r line || [[ -n $line ]]; do
        if fp=$(key_fingerprint "$line" 2>/dev/null); then
            ((n+=1))
            if (( n == answer )); then selected=1; continue; fi
        fi
        printf '%s\n' "$line" >> "$tmp" || return 1
    done < "$AUTH_FILE"
    (( selected )) || { fail '编号不存在。'; return 1; }
    if (( n == 1 )); then
        say '[危险] 这是最后一条有效公钥。'
        confirm '确认删除最后一条；可能失去远程访问' || return 0
    fi
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        confirm '当前为 SSH 会话；确认当前连接不依赖该公钥' || return 0
    fi
    backup_auth || return 1
    chmod 600 "$tmp" && sync_home_owner "$tmp" && mv -f -- "$tmp" "$AUTH_FILE" || return 1
    [[ $(stat -c %a "$AUTH_FILE") == 600 ]] || { fail '删除后权限验证失败。'; return 1; }
    say "已删除第 $answer 条，剩余 $(key_count) 条有效公钥。"
    log_event delete_key success "index=$answer"
}
fetch_keys() {
    local url=$1 tmp
    command -v curl >/dev/null || { fail '需要 curl。'; return 1; }
    [[ $url == https://* && $url != *'@'* && $url != *' '* ]] || { fail '仅允许不含凭据的 HTTPS URL。'; return 1; }
    tmp=$(mktemp) || return 1; TMP_FILES+=("$tmp")
    curl --fail --silent --show-error --proto '=https' --proto-redir '=https' \
        --location --max-redirs 2 --connect-timeout 5 --max-time 15 --max-filesize 65536 \
        --output "$tmp" "$url" || return 1
    [[ -s $tmp && $(wc -c < "$tmp") -le 65536 ]] || { fail '下载内容为空或超过 64 KiB。'; return 1; }
    say "来源：$url（请核对密钥所有权）"
    add_keys "$tmp"
}
generate_key() {
    local dest="$HOME/.ssh/sshkey" tmpdir pass backup_dir
    init_env || return 1
    say '推荐在客户端生成密钥，只把 .pub 公钥导入服务器。'
    confirm '仍要在服务器生成私钥' || return 0
    [[ ! -L $dest && ! -L $dest.pub ]] || { fail '拒绝覆盖符号链接形式的密钥文件。'; return 1; }
    if [[ -e $dest || -e $dest.pub ]]; then
        say "已有密钥：$dest"
        confirm '确认覆盖现有密钥' && confirm '再次确认：旧私钥会被替换' || return 0
    fi
    read -r -s -p '输入新私钥口令（可留空，不建议）：' pass || return 1; say
    tmpdir=$(mktemp -d "$HOME/.ssh/.keygen.XXXXXXXX") || return 1
    KEY_TMP_DIR=$tmpdir
    if ! ssh-keygen -q -t ed25519 -C 'sshkey_manager@local' -f "$tmpdir/sshkey" -N "$pass"; then
        unset pass; cleanup_key_temp; return 1
    fi
    unset pass
    chmod 600 "$tmpdir/sshkey" && chmod 644 "$tmpdir/sshkey.pub" && sync_home_owner "$tmpdir/sshkey" "$tmpdir/sshkey.pub" || { cleanup_key_temp; return 1; }
    backup_dir=$(mktemp -d "$HOME/.ssh/.key-backup.XXXXXXXX") || { cleanup_key_temp; return 1; }
    KEY_BACKUP_DIR=$backup_dir
    KEY_DEST=$dest
    KEY_HAD_PRIV=0; KEY_HAD_PUB=0
    [[ -e $dest ]] && KEY_HAD_PRIV=1
    [[ -e $dest.pub ]] && KEY_HAD_PUB=1
    KEY_TX_ACTIVE=1
    if (( KEY_HAD_PRIV )); then mv -- "$dest" "$backup_dir/sshkey" || { rollback_generated_key; cleanup_key_temp; return 1; }; fi
    if (( KEY_HAD_PUB )); then mv -- "$dest.pub" "$backup_dir/sshkey.pub" || { rollback_generated_key; cleanup_key_temp; return 1; }; fi
    mv -- "$tmpdir/sshkey" "$dest" || { rollback_generated_key; cleanup_key_temp; return 1; }
    mv -- "$tmpdir/sshkey.pub" "$dest.pub" || { rollback_generated_key; cleanup_key_temp; return 1; }
    add_keys "$dest.pub" || { rollback_generated_key; cleanup_key_temp; return 1; }
    if (( LAST_ADDED == 0 )); then
        say '[提示] 未确认授权新公钥，已回滚本次密钥生成。'
        rollback_generated_key
        cleanup_key_temp
        return 1
    fi
    KEY_TX_ACTIVE=0
    cleanup_key_temp
    if (( KEY_HAD_PRIV || KEY_HAD_PUB )); then say "旧密钥备份：$backup_dir"; else rmdir -- "$backup_dir" 2>/dev/null || :; fi
    say "私钥：$dest（权限 600）。请通过安全方式备份至客户端。"
    if confirm '确认在当前终端显示完整私钥'; then
        say '[警告] 请确保终端记录与旁观者不会泄露此私钥。'
        cat -- "$dest"
    fi
    log_event generate_key success
}

sshd_bin() { if command -v sshd >/dev/null; then command -v sshd; elif [[ -x /usr/sbin/sshd ]]; then say /usr/sbin/sshd; else return 1; fi; }
effective() { local bin; bin=$(sshd_bin) || return 1; "$bin" -T -C "user=${1:-$(id -un)},host=localhost,addr=127.0.0.1" 2>/dev/null; }
active_ports() {
    command -v ss >/dev/null || return 1
    ss -H -ltn 2>/dev/null | awk '{print $4}' | sed -nE 's/.*:([0-9]+)$/\1/p' | sort -un
}
configured_ports() { effective | awk '$1=="port"{print $2}' | sort -un; }
ssh_listening_ports() {
    local pid
    pid=$(systemctl show --property=MainPID --value "${1:-$SERVICE}") || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    ss -H -ltnp | awk -v pid="$pid" '
        index($0, "pid=" pid ",") {
            sub(/^.*:/, "", $4)
            if ($4 ~ /^[0-9]+$/) print $4
        }
    ' | sort -un
}
wait_for_ssh_ports() {
    local expected=$1 actual attempt
    for ((attempt=0; attempt<20; attempt++)); do
        if actual=$(ssh_listening_ports) && [[ $actual == "$expected" ]]; then
            return 0
        fi
        sleep 0.25
    done
    fail "SSH 监听端口与配置不符（预期 ${expected//$'\n'/,}，实际 ${actual//$'\n'/,}）。"
}
service_detect() {
    if command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; then
        if systemctl is-active --quiet ssh.socket || systemctl is-active --quiet sshd.socket; then
            fail '检测到 systemd SSH socket 激活；该模式的端口修改需手工操作。'
            return 1
        fi
        if systemctl is-active --quiet ssh.service; then SERVICE=ssh.service
        elif systemctl is-active --quiet sshd.service; then SERVICE=sshd.service
        else fail '找不到运行中的 ssh.service 或 sshd.service。'; return 1; fi
    else
        fail '需要运行中的 systemd SSH 服务；其他服务模式请手工管理。'; return 1
    fi
}
reload_service() {
    local bin
    bin=$(sshd_bin) || return 1
    "$bin" -t || return 1
    systemctl reload "$SERVICE" || return 1
    systemctl is-active --quiet "$SERVICE"
}
begin_tx() {
    require_root && [[ -f $SSH_CONFIG && ! -L $SSH_CONFIG ]] || return 1
    command -v flock >/dev/null || { fail '需要 flock 以防止并发修改。'; return 1; }
    exec 9>/run/lock/sshkey-manager.lock || return 1
    flock -n 9 || { fail '已有 SSH 配置修改正在进行。'; return 1; }
    tx_setup || { flock -u 9; return 1; }
}
tx_setup() {
    service_detect || return 1
    "$(sshd_bin)" -t || { fail '原始 SSH 配置已有语法错误。'; return 1; }
    install -d -m 700 "$BACKUP_DIR" || return 1
    TX_DIR=$(mktemp -d "$BACKUP_DIR/tx.XXXXXXXX") || return 1
    cp -p -- "$SSH_CONFIG" "$TX_DIR/sshd_config" || return 1
    [[ -s $TX_DIR/sshd_config ]] || { fail '配置备份校验失败。'; return 1; }
    configured_ports > "$TX_DIR/ports" || return 1
    [[ -s $TX_DIR/ports ]] || { fail '无法记录原始 SSH 端口。'; return 1; }
    systemctl is-active "$SERVICE" > "$TX_DIR/service" || return 1
    if command -v ufw >/dev/null; then
        ufw status numbered > "$TX_DIR/ufw.before" 2>&1 || say '[警告] 无法读取 ufw 状态快照，已跳过。' >&2
    fi
    if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --list-all > "$TX_DIR/firewalld.before" 2>&1 || say '[警告] 无法读取 firewalld 运行时快照，已跳过。' >&2
        firewall-cmd --permanent --list-all > "$TX_DIR/firewalld.permanent.before" 2>&1 || say '[警告] 无法读取 firewalld 永久规则快照，已跳过。' >&2
    fi
    TX_ACTIVE=1
    say "事务备份：$TX_DIR"
}
rollback() {
    local failed=0 expected restored
    (( TX_ACTIVE )) || return 0
    if restored=$(mktemp "${SSH_CONFIG%/*}/.sshkey-manager.XXXXXXXX"); then
        TMP_FILES+=("$restored")
        cp -p -- "$TX_DIR/sshd_config" "$restored" && mv -f -- "$restored" "$SSH_CONFIG" || failed=1
    else
        failed=1
    fi
    expected=$(<"$TX_DIR/ports")
    if (( ! failed )); then
        if reload_service; then
            wait_for_ssh_ports "$expected" || failed=1
        else
            fail '原配置已写回，但重新加载 SSH 服务失败。'
            failed=1
        fi
    else
        fail '无法写回原始 SSH 配置。'
    fi
    # Keep access rules in place if restoring the original listeners failed.
    if (( ! failed )); then
        case $FW_ADDED in
            ufw:*) ufw delete allow "${FW_ADDED#*:}"/tcp || failed=1 ;;
            firewalld:*) firewall-cmd --permanent --remove-port="${FW_ADDED#*:}"/tcp && firewall-cmd --reload || failed=1 ;;
        esac
        if [[ -n $SE_ADDED ]]; then semanage port -d -t ssh_port_t -p tcp "$SE_ADDED" || failed=1; fi
    elif [[ -n $FW_ADDED || -n $SE_ADDED ]]; then
        say '[警告] 保留本次添加的端口访问规则，等待人工检查。' >&2
    fi
    end_tx
    if (( failed )); then
        log_event rollback failure
        fail "恢复未完全成功！请检查 $TX_DIR 并使用控制台修复。"
        return 1
    fi
    log_event rollback success
    say "已恢复原始配置，备份保留在 $TX_DIR"
}
end_tx() {
    TX_ACTIVE=0
    FW_ADDED=''
    SE_ADDED=''
    flock -u 9 2>/dev/null || :
}
commit_tx() {
    end_tx
    log_event "$1" success
    say "操作完成；备份：$TX_DIR"
}
abort_tx() {
    fail "$1"
    rollback
    return 1
}

# Only the main global section is edited. Conflicting Match or drop-in settings fail verification.
write_config() {
    local directives=$1 kind=$2 tmp bin
    tmp=$(mktemp "${SSH_CONFIG%/*}/.sshkey-manager.XXXXXXXX") || return 1; TMP_FILES+=("$tmp")
    {
        say '# BEGIN sshkey-manager managed settings' &&
        printf '%s\n' "$directives" &&
        awk -v kind="$kind" '
            /^# BEGIN sshkey-manager managed settings$/ {managed=1; next}
            /^# END sshkey-manager managed settings$/ {managed=0; next}
            managed && kind=="port" && tolower($1)!="port" {print}
            managed && kind=="auth" && tolower($1)=="port" {print}
        ' "$SSH_CONFIG" &&
        say '# END sshkey-manager managed settings' &&
        awk -v kind="$kind" '
            /^# BEGIN sshkey-manager managed settings$/ {managed=1; next}
            /^# END sshkey-manager managed settings$/ {managed=0; next}
            managed {next}
            { line=tolower($0) }
            !matchblock && line ~ /^[[:space:]]*match([[:space:]]|=)/ {matchblock=1}
            !matchblock && ((kind=="port" && line ~ /^[[:space:]]*port([[:space:]]|=)/) || (kind=="auth" && line ~ /^[[:space:]]*(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|pubkeyauthentication)([[:space:]]|=)/)) {
                print "# sshkey-manager previous: " $0; next
            }
            {print}
        ' "$SSH_CONFIG"
    } > "$tmp" || return 1
    bin=$(sshd_bin) && "$bin" -t -f "$tmp" || return 1
    chmod --reference="$SSH_CONFIG" "$tmp" && chown --reference="$SSH_CONFIG" "$tmp" && mv -f -- "$tmp" "$SSH_CONFIG"
}
config_conflicts() {
    local directive=$1 warn_only=${2:-0}
    if [[ -d /etc/ssh/sshd_config.d ]] && grep -Ein "^[[:space:]]*(${directive})([[:space:]]|=)" /etc/ssh/sshd_config.d/*.conf 2>/dev/null; then
        if (( warn_only )); then
            say '[提示] 配置片段中存在相关指令；将由 sshd_config 顶部托管块覆盖，并以 sshd -T 生效结果为准。'
            return 0
        fi
        fail '配置片段中存在相关指令；请手工检查后再操作。'
        return 1
    fi
}
kbd_auth_directive() {
    local bin data
    bin=$(sshd_bin) || return 1
    data=$("$bin" -T 2>/dev/null) || return 1
    if awk '$1=="kbdinteractiveauthentication"{found=1} END{exit !found}' <<< "$data"; then
        say KbdInteractiveAuthentication
    elif awk '$1=="challengeresponseauthentication"{found=1} END{exit !found}' <<< "$data"; then
        say ChallengeResponseAuthentication
    else
        say KbdInteractiveAuthentication
    fi
}
set_password() {
    local mode=$1 bin data kbd_dir kbd_key auth_count
    require_root || return 1
    if [[ $mode == no ]]; then
        say '此操作将关闭所有 SSH 用户的密码认证和键盘交互认证。'
        auth_count=$(key_count)
        say "当前授权文件（$AUTH_FILE）有效公钥：$auth_count 条。"
        confirm '确认关闭所有 SSH 用户的密码登录（请先确保公钥登录可用）' || return 0
        if (( auth_count == 0 )); then
            say '[危险] 当前授权文件中没有有效公钥，关闭密码登录可能导致无法通过 SSH 登录！'
            confirm '仍要强制关闭密码登录' || return 0
        fi
    fi
    config_conflicts 'PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|PubkeyAuthentication' 1 || return 1
    if grep -Eiq '^[[:space:]]*Match([[:space:]]|=)' "$SSH_CONFIG" /etc/ssh/sshd_config.d/*.conf 2>/dev/null; then
        fail '存在 Match 配置，无法确认所有连接的认证结果；请手工修改。'
        return 1
    fi
    kbd_dir=$(kbd_auth_directive) || { fail '无法读取当前 sshd 全局配置以确定键盘交互认证指令。'; return 1; }
    kbd_key=${kbd_dir,,}
    begin_tx || return 1
    if [[ $mode == no ]]; then
        write_config "$(printf 'PasswordAuthentication no\n%s no\nPubkeyAuthentication yes' "$kbd_dir")" auth || { rollback; return 1; }
    else
        write_config "$(printf 'PasswordAuthentication yes\n%s yes\nPubkeyAuthentication yes' "$kbd_dir")" auth || { rollback; return 1; }
    fi
    bin=$(sshd_bin) && data=$("$bin" -T) || { abort_tx '无法读取修改后的 SSH 全局配置。'; return 1; }
    [[ $(awk '$1=="passwordauthentication"{print $2}' <<< "$data") == "$mode" ]] || { abort_tx 'PasswordAuthentication 生效值与预期不符（可能被其他配置片段优先覆盖）。'; return 1; }
    [[ $(awk -v k="$kbd_key" '$1==k{print $2}' <<< "$data") == "$mode" ]] || { abort_tx "$kbd_dir 生效值与预期不符（可能被其他配置片段优先覆盖）。"; return 1; }
    [[ $(awk '$1=="pubkeyauthentication"{print $2}' <<< "$data") == yes ]] || { abort_tx 'PubkeyAuthentication 生效值与预期不符。'; return 1; }
    reload_service || { rollback; return 1; }
    if [[ $mode == no ]]; then
        say '已关闭所有 SSH 用户的密码认证和键盘交互认证。'
    else
        say '已开启 SSH 密码认证和键盘交互认证。'
    fi
    commit_tx "password_$mode"
}
open_port() {
    local port=$1
    if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
        if ! ufw status | grep -Eq "^${port}/tcp[[:space:]]+ALLOW"; then
            ufw allow "$port"/tcp || return 1
            FW_ADDED="ufw:$port"
        fi
    elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        if ! firewall-cmd --permanent --query-port="$port"/tcp >/dev/null 2>&1; then
            firewall-cmd --permanent --add-port="$port"/tcp || return 1
            FW_ADDED="firewalld:$port"
            firewall-cmd --reload || return 1
        fi
    fi
    if command -v getenforce >/dev/null && [[ $(getenforce) == Enforcing ]]; then
        command -v semanage >/dev/null || { fail 'SELinux Enforcing 且缺少 semanage。'; return 1; }
        if ! semanage port -l | awk '$1=="ssh_port_t"{print}' | grep -Eq "(^|[,[:space:]])${port}([,[:space:]]|$)"; then
            semanage port -a -t ssh_port_t -p tcp "$port" || return 1
            SE_ADDED=$port
        fi
    fi
}
change_port() {
    local new ports listening expected directives
    require_root || return 1
    read -r -p '新端口 (1-65535)：' new || return 1
    [[ $new =~ ^[0-9]{1,5}$ ]] || { fail '端口无效。'; return 1; }
    new=$((10#$new))
    (( new >= 1 && new <= 65535 )) || { fail '端口必须在 1 到 65535 之间。'; return 1; }
    config_conflicts Port || return 1
    service_detect || return 1
    ports=$(configured_ports) || return 1
    [[ -n $ports ]] || { fail '无法确定当前有效端口。'; return 1; }
    if [[ $ports == "$new" ]]; then
        wait_for_ssh_ports "$ports" && say "SSH 已在端口 $new 监听。"
        return
    fi
    say '请先在云服务商安全组放行新端口；脚本无法验证云安全组。'
    confirm '已放行安全组并保持当前 SSH 会话' || return 0
    begin_tx || return 1
    if [[ $(<"$TX_DIR/ports") != "$ports" ]] || ! wait_for_ssh_ports "$ports"; then
        end_tx
        fail '当前配置或监听状态已变化，请检查后重试。'
        return 1
    fi
    if ! grep -Fxq -- "$new" <<< "$ports"; then
        if ! listening=$(active_ports) || grep -Fxq -- "$new" <<< "$listening"; then
            end_tx
            fail "无法确认端口 $new 可用。"
            return 1
        fi
        expected=$(printf '%s\n' "$ports" "$new" | sort -un) || { end_tx; return 1; }
        directives=$(awk '{print "Port " $1}' <<< "$expected") || { end_tx; return 1; }
        open_port "$new" || { abort_tx "无法放行端口 $new。"; return 1; }
        apply_ports "$directives" "$expected" || { rollback; return 1; }
    fi
    say "新端口 $new 和旧端口均在监听。"
    if confirm '确认关闭旧 SSH 端口监听'; then
        apply_ports "Port $new" "$new" || { rollback; return 1; }
        say '旧防火墙规则未自动删除；请确认其他服务用途后手工清理。'
        commit_tx port_change
    else
        say '保留新旧端口监听。'
        commit_tx port_transition
    fi
}
apply_ports() {
    local directives=$1 expected=$2 actual
    write_config "$directives" port || { fail '写入 SSH 端口配置失败。'; return 1; }
    if ! actual=$(configured_ports) || [[ $actual != "$expected" ]]; then
        fail "有效端口配置异常（预期 ${expected//$'\n'/,}，实际 ${actual//$'\n'/,}）。"
        return 1
    fi
    reload_service || { fail '重新加载 SSH 服务失败。'; return 1; }
    wait_for_ssh_ports "$expected"
}
show_ssh_status() {
    local unit service_id listening bin data ports password pubkey
    local -A shown_services=()
    [[ -r /etc/os-release ]] && ( . /etc/os-release; say "系统：${PRETTY_NAME:-未知}" )
    say "用户：$(id -un)（授权文件：$AUTH_FILE）"
    if command -v systemctl >/dev/null; then
        for unit in ssh.service sshd.service ssh.socket sshd.socket; do
            systemctl is-active --quiet "$unit" || continue
            service_id=$(systemctl show --property=Id --value "$unit" 2>/dev/null) || service_id=$unit
            service_id=${service_id:-$unit}
            [[ ${shown_services[$service_id]+yes} ]] && continue
            shown_services[$service_id]=1
            say "运行中的 SSH 单元：$service_id"
            if [[ $unit == *.service ]] && listening=$(ssh_listening_ports "$service_id" 2>/dev/null) && [[ -n $listening ]]; then
                say "实际监听端口：${listening//$'\n'/, }"
            fi
        done
    fi
    if ! bin=$(sshd_bin); then
        say '[提示] 找不到 sshd，无法读取全局配置。'
    elif data=$("$bin" -T 2>&1); then
        ports=$(awk '$1=="port"{print $2}' <<< "$data" | paste -sd, -)
        password=$(awk '$1=="passwordauthentication"{print $2; exit}' <<< "$data")
        pubkey=$(awk '$1=="pubkeyauthentication"{print $2; exit}' <<< "$data")
        say "全局配置：端口 ${ports:-未返回}，密码认证 ${password:-未返回}，公钥认证 ${pubkey:-未返回}"
    else
        say '[提示] sshd 无法读取全局配置：'
        say "${data:-sshd -T 未返回错误详情。}"
    fi
    say "当前授权公钥：$(key_count)"
    if command -v ufw >/dev/null; then ufw status | head -1; fi
    if command -v firewall-cmd >/dev/null; then firewall-cmd --state 2>/dev/null || :; fi
    if command -v getenforce >/dev/null; then say "SELinux：$(getenforce)"; fi
}
edit_auth() {
    local -a editor_cmd=()
    local rc
    init_env && backup_auth || return 1
    read -r -a editor_cmd <<< "${EDITOR:-vi}"
    (( ${#editor_cmd[@]} )) || editor_cmd=(vi)
    "${editor_cmd[@]}" "$AUTH_FILE"
    rc=$?
    chmod 600 "$AUTH_FILE" || return 1
    sync_home_owner "$AUTH_FILE" || return 1
    return "$rc"
}
main() {
    local choice tmp user url
    command -v ssh-keygen >/dev/null || { fail '需要 ssh-keygen。'; exit 1; }
    while :; do
        say '=== SSH Key 密钥管理 ==='
        show_ssh_status
        say '1 生成密钥  2 手动添加公钥  3 GitHub 导入  4 URL 导入'
        say '5 编辑授权文件  6 查看公钥  d 删除公钥'
        say '7 关闭所有 SSH 用户的密码登录  8 开启密码登录  9 修改端口  0 退出'
        read -r -p '选择：' choice || break
        case $choice in
            1) generate_key ;;
            2) user=''; read -r -p '粘贴公钥：' user || continue; tmp=$(mktemp) || continue; TMP_FILES+=("$tmp"); printf '%s\n' "$user" > "$tmp"; add_keys "$tmp" ;;
            3) user=''; read -r -p 'GitHub 用户名：' user || continue; if [[ $user =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ && $user != *--* ]]; then fetch_keys "https://github.com/$user.keys"; else fail '用户名格式无效。'; fi ;;
            4) url=''; read -r -p 'HTTPS 公钥 URL：' url || continue; fetch_keys "$url" ;;
            5) edit_auth ;;
            6) list_keys ;;
            d|D) delete_key ;;
            7) set_password no ;;
            8) set_password yes ;;
            9) change_port ;;
            0) break ;;
            *) fail '无效选择。' ;;
        esac
        cleanup_temp_files
        pause
    done
}
[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
